using System.Collections;
using System.Text.Json;

namespace Kite;

internal readonly record struct WorkspaceSessionKey(string HostId, string SessionId)
{
    public bool IsValid => !string.IsNullOrEmpty(HostId) && !string.IsNullOrEmpty(SessionId);
}

internal sealed record ArchivePreferredNextPayload(string host_id, string session_id)
{
    public static ArchivePreferredNextPayload? FromKey(WorkspaceSessionKey? key) =>
        key is { IsValid: true } valid ? new ArchivePreferredNextPayload(valid.HostId, valid.SessionId) : null;
}

internal sealed record SessionListFilterCriteria(
    bool ShowArchived = false,
    SessionListFilter Filter = SessionListFilter.All,
    string? ProviderFilter = null,
    string Query = "",
    bool GroupByProject = false);

internal static class SessionListMatcher
{
    public static bool MatchesQuery(JsonElement session, string host, string query)
    {
        if (query.Length == 0) return true;
        bool Matches(string value) => value.Contains(query, StringComparison.CurrentCultureIgnoreCase);
        var gitWorkspace = GitWorkspaceSummary.From(session.Field("git_workspace"));
        var handoffOrigin = SessionHandoffOrigin.From(session.Field("handoff_origin"));
        return new[]
            {
                host,
                session.Text("title"),
                session.Text("preview"),
                session.Text("provider"),
                gitWorkspace?.RepoName ?? "",
                gitWorkspace?.Branch ?? "",
                handoffOrigin?.FromTitle ?? "",
                handoffOrigin?.FromMachine ?? "",
            }.Any(Matches)
            || session.Array("subagents").Any(task =>
                new[]
                {
                    task.Text("name"),
                    task.Text("task"),
                    task.Text("machine"),
                    task.Text("provider"),
                    task.Text("role"),
                    task.Text("label"),
                }.Any(Matches));
    }
}

internal enum SessionArchiveOutcome
{
    Succeeded,
    DuplicateIgnored,
    TimedOut,
    Failed,
}

internal readonly record struct SessionArchiveResult(
    SessionArchiveOutcome Outcome,
    long Generation = 0,
    WorkspaceSessionKey? PreferredNext = null,
    bool ClearedSelection = false,
    bool RolledBack = false,
    bool SnapshotAlreadyMatched = false,
    string? ErrorMessage = null);

/// <summary>
/// Holds the client's empty-state lock after archiving the last visible session (e.g. under an active
/// filter or search). Does NOT unlock when Core auto-switches to an out-of-filter non-null session;
/// unlocks only when Core itself reports empty selection, the user completes an explicit navigation or
/// session creation, or the triggering archive fails/times out while its nav generation is still current.
/// </summary>
internal sealed class ClearedSelectionLock
{
    public bool IsActive { get; private set; }
    public long? NavGeneration { get; private set; }

    public void Enter(long navGeneration)
    {
        IsActive = true;
        NavGeneration = navGeneration;
    }

    public bool ReconcileWithSnapshot(string? selectedHost, string? selectedSession)
    {
        if (!IsActive) return false;
        if (string.IsNullOrEmpty(selectedHost) || string.IsNullOrEmpty(selectedSession))
        {
            IsActive = false;
            NavGeneration = null;
            return true;
        }
        return false;
    }

    public bool ReleaseOnNavigation()
    {
        if (!IsActive) return false;
        IsActive = false;
        NavGeneration = null;
        return true;
    }

    public bool RestoreOnArchiveFailure(long expectedNavGeneration, Func<long, bool> isGenerationCurrent)
    {
        if (!IsActive || NavGeneration != expectedNavGeneration || !isGenerationCurrent(expectedNavGeneration))
        {
            return false;
        }
        IsActive = false;
        NavGeneration = null;
        return true;
    }
}

/// <summary>
/// Per-session optimistic archive coordinator and visible-list neighbor resolver.
/// Tracks per-key <see cref="ArchivingKeys"/> (preventing duplicate submits for the same session while
/// allowing free switching or archiving of other sessions) and <see cref="PendingArchiveOverrides"/>
/// with monotonic per-key generations for immediate UI feedback, snapshot reconciliation, and failure rollback.
/// </summary>
internal sealed class SessionArchiveCoordinator
{
    public const int DefaultArchiveTimeoutMs = 30_000;

    private sealed record ArchiveEntry(bool TargetArchived, long Generation, bool InFlight);

    private readonly Dictionary<WorkspaceSessionKey, ArchiveEntry> entries = new();
    private long nextGeneration;

    public IReadOnlyCollection<WorkspaceSessionKey> ArchivingKeys =>
        entries.Where(static kv => kv.Value.InFlight).Select(static kv => kv.Key).ToArray();

    public IReadOnlyDictionary<WorkspaceSessionKey, bool> PendingArchiveOverrides =>
        entries.ToDictionary(static kv => kv.Key, static kv => kv.Value.TargetArchived);

    public bool IsArchiving(WorkspaceSessionKey key) =>
        entries.TryGetValue(key, out var entry) && entry.InFlight;

    public bool EffectiveArchived(WorkspaceSessionKey key, bool coreArchived) =>
        entries.TryGetValue(key, out var entry) ? entry.TargetArchived : coreArchived;

    public bool TryBegin(WorkspaceSessionKey key, bool targetArchived, out long generation)
    {
        if (entries.TryGetValue(key, out var existing) && existing.InFlight)
        {
            generation = 0;
            return false;
        }
        generation = ++nextGeneration;
        entries[key] = new ArchiveEntry(targetArchived, generation, InFlight: true);
        return true;
    }

    public bool CompleteSuccess(WorkspaceSessionKey key, long generation, bool snapshotAlreadyMatches)
    {
        if (!entries.TryGetValue(key, out var existing) || existing.Generation != generation)
        {
            return false;
        }
        if (snapshotAlreadyMatches)
        {
            entries.Remove(key);
        }
        else
        {
            entries[key] = existing with { InFlight = false };
        }
        return true;
    }

    public bool CompleteFailure(WorkspaceSessionKey key, long generation)
    {
        if (!entries.TryGetValue(key, out var existing) || existing.Generation != generation)
        {
            return false;
        }
        entries.Remove(key);
        return true;
    }

    public bool ReconcileWithSnapshot(JsonElement snapshot)
    {
        if (snapshot.ValueKind != JsonValueKind.Object || entries.Count == 0)
        {
            return false;
        }

        var sessionArchived = new Dictionary<WorkspaceSessionKey, bool>();
        foreach (var conn in snapshot.Array("host_connections"))
        {
            string hostId = conn.Text("host_id");
            foreach (var session in conn.Array("sessions"))
            {
                sessionArchived[new WorkspaceSessionKey(hostId, session.Text("id"))] = session.Flag("archived");
            }
        }

        List<WorkspaceSessionKey>? toRemove = null;
        foreach (var (key, entry) in entries)
        {
            if (entry.InFlight) continue;
            if (!sessionArchived.TryGetValue(key, out bool actualArchived) || actualArchived == entry.TargetArchived)
            {
                (toRemove ??= new List<WorkspaceSessionKey>()).Add(key);
            }
        }

        if (toRemove is null || toRemove.Count == 0)
        {
            return false;
        }

        foreach (var key in toRemove)
        {
            entries.Remove(key);
        }
        return true;
    }

    public bool ClearSettledIfGeneration(WorkspaceSessionKey key, long generation)
    {
        if (!entries.TryGetValue(key, out var existing) || existing.InFlight || existing.Generation != generation)
        {
            return false;
        }
        entries.Remove(key);
        return true;
    }

    public string BuildOverrideSignature()
    {
        if (entries.Count == 0) return "";
        return string.Join(
            ",",
            entries
                .OrderBy(static kv => kv.Key.HostId, StringComparer.Ordinal)
                .ThenBy(static kv => kv.Key.SessionId, StringComparer.Ordinal)
                .Select(static kv => $"{kv.Key.HostId}/{kv.Key.SessionId}={(kv.Value.TargetArchived ? '1' : '0')}:{(kv.Value.InFlight ? '1' : '0')}"));
    }

    /// <summary>
    /// Computes the next visible session after removing <paramref name="removedKey"/>:
    /// prefers the next item, falls back to the previous item when last, and returns <c>null</c> when none remain.
    /// </summary>
    public static WorkspaceSessionKey? ComputeNextCandidate(
        IReadOnlyList<WorkspaceSessionKey> visibleSessions,
        WorkspaceSessionKey removedKey)
    {
        int index = -1;
        for (int i = 0; i < visibleSessions.Count; i++)
        {
            if (visibleSessions[i] == removedKey)
            {
                index = i;
                break;
            }
        }
        if (index < 0) return null;

        for (int i = index + 1; i < visibleSessions.Count; i++)
        {
            if (visibleSessions[i] != removedKey) return visibleSessions[i];
        }
        for (int i = index - 1; i >= 0; i--)
        {
            if (visibleSessions[i] != removedKey) return visibleSessions[i];
        }
        return null;
    }

    /// <summary>
    /// Computes the exact visually ordered list of sessions matching the current sidebar filters,
    /// provider filter, search query, optimistic archive overrides, cross-host ordering, and project grouping.
    /// </summary>
    public static IReadOnlyList<WorkspaceSessionKey> ComputeVisibleSessionOrder(
        JsonElement snapshot,
        SessionListFilterCriteria criteria,
        Func<WorkspaceSessionKey, bool, bool> effectiveArchived,
        bool selectionCleared = false)
    {
        if (snapshot.ValueKind != JsonValueKind.Object) return Array.Empty<WorkspaceSessionKey>();
        var order = snapshot.Field("workspace_session_order");
        if (order.ValueKind != JsonValueKind.Array) return Array.Empty<WorkspaceSessionKey>();

        string query = (criteria.Query ?? "").Trim();
        string selectedHost = snapshot.Text("selected_host");
        string selectedSession = snapshot.Text("selected_session");
        var workspaces = snapshot.Array("host_connections").ToArray();
        var pendingActions = snapshot.Array("pending_actions").ToArray();

        var hostNames = snapshot.Array("hosts").ToDictionary(h => h.Text("id"), h => h.Text("host"));
        var connections = workspaces.ToDictionary(w => w.Text("host_id"), w => w.Text("connection"));
        var rows = new Dictionary<WorkspaceSessionKey, JsonElement>();
        foreach (var w in workspaces)
        {
            string hostId = w.Text("host_id");
            foreach (var s in w.Array("sessions"))
            {
                rows[new WorkspaceSessionKey(hostId, s.Text("id"))] = s;
            }
        }

        var approvalTargets = pendingActions
            .Where(p => p.Text("kind") == "Approval")
            .Select(p => new WorkspaceSessionKey(p.Text("host_id"), p.Text("session_id")))
            .ToHashSet();
        var questionTargets = pendingActions
            .Where(p => p.Text("kind") == "Question")
            .Select(p => new WorkspaceSessionKey(p.Text("host_id"), p.Text("session_id")))
            .ToHashSet();

        bool activeHasResponse = !selectionCleared && SessionStatusPresenter.IsActiveResponsePhase(snapshot.Text("response_phase"));
        bool activeIsPaused = !selectionCleared && snapshot.Text("agent_pause") == "Paused";

        var candidates = new List<(WorkspaceSessionKey Key, JsonElement Session)>();
        foreach (var keyElem in order.Array())
        {
            var key = new WorkspaceSessionKey(keyElem.Text("host_id"), keyElem.Text("session_id"));
            if (!rows.TryGetValue(key, out var session) || !hostNames.TryGetValue(key.HostId, out var hostName))
            {
                continue;
            }
            bool selected = !selectionCleared && key.HostId == selectedHost && key.SessionId == selectedSession;
            bool isArchived = effectiveArchived(key, session.Flag("archived"));
            if (criteria.ShowArchived != isArchived) continue;
            if (session.Flag("delegated_child") && query.Length == 0 && !selected) continue;
            if (!string.IsNullOrEmpty(criteria.ProviderFilter)
                && !string.Equals(session.Text("provider"), criteria.ProviderFilter, StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }
            if (!SessionListMatcher.MatchesQuery(session, hostName, query)) continue;

            bool connected = connections.TryGetValue(key.HostId, out var connState) && connState == "Connected";
            var status = SessionStatusPresenter.Resolve(
                session.Text("status"),
                connected,
                hasActiveResponse: selected && activeHasResponse,
                hasApproval: approvalTargets.Contains(key) || (selected && snapshot.Field("approval").ValueKind == JsonValueKind.Object),
                hasQuestion: questionTargets.Contains(key) || (selected && snapshot.Field("question").ValueKind == JsonValueKind.Object),
                isPaused: selected && activeIsPaused);

            if (!SessionRowPresenter.MatchesFilter(status, criteria.Filter, isArchived)) continue;
            candidates.Add((key, session));
        }

        if (criteria.GroupByProject && candidates.Count > 0)
        {
            var groups = ProjectGrouping.Group(
                candidates,
                Strings.ProjectGroupOther,
                row => GitWorkspaceSummary.From(row.Session.Field("git_workspace")));
            return groups.SelectMany(static g => g.Items.Select(static item => item.Key)).ToArray();
        }

        return candidates.Select(static item => item.Key).ToArray();
    }

    public static WorkspaceSessionKey? ResolveNextCandidateForArchive(
        JsonElement snapshot,
        WorkspaceSessionKey targetKey,
        bool targetArchived,
        SessionListFilterCriteria criteria,
        Func<WorkspaceSessionKey, bool, bool> effectiveArchived,
        IReadOnlyList<WorkspaceSessionKey>? explicitVisibleOrder = null,
        bool selectionCleared = false)
    {
        if (!targetArchived) return null;

        var primaryList = explicitVisibleOrder
            ?? ComputeVisibleSessionOrder(
                snapshot,
                criteria with { ShowArchived = false },
                effectiveArchived,
                selectionCleared);

        if (primaryList.Contains(targetKey))
        {
            return ComputeNextCandidate(primaryList, targetKey);
        }

        var unfilteredActive = ComputeVisibleSessionOrder(
            snapshot,
            new SessionListFilterCriteria(
                ShowArchived: false,
                Filter: SessionListFilter.All,
                ProviderFilter: null,
                Query: "",
                GroupByProject: criteria.GroupByProject),
            effectiveArchived,
            selectionCleared);
        return ComputeNextCandidate(unfilteredActive, targetKey);
    }

    public async Task<SessionArchiveResult> ExecuteArchiveAsync(
        WorkspaceSessionKey targetKey,
        bool targetArchived,
        bool isCurrentlySelected,
        WorkspaceSessionKey? nextCandidate,
        SessionReadCoordinator openCoordinator,
        Action onStateChanged,
        Action<WorkspaceSessionKey, long> onClearSelection,
        Action<WorkspaceSessionKey, long> onRestoreClearedSelection,
        Func<string, string, bool, WorkspaceSessionKey?, Task> commitArchiveAsync,
        Func<bool> snapshotMatchesTarget,
        int timeoutMs = DefaultArchiveTimeoutMs)
    {
        if (!TryBegin(targetKey, targetArchived, out long generation))
        {
            return new SessionArchiveResult(SessionArchiveOutcome.DuplicateIgnored);
        }
        onStateChanged();

        long? clearedGen = null;
        WorkspaceSessionKey? preferredNext = targetArchived && isCurrentlySelected && nextCandidate is { IsValid: true } next
            ? next
            : null;
        if (targetArchived && isCurrentlySelected && preferredNext is null)
        {
            long gen = openCoordinator.BeginNavigation();
            clearedGen = gen;
            onClearSelection(targetKey, gen);
        }

        Task commitTask;
        try
        {
            commitTask = commitArchiveAsync(targetKey.HostId, targetKey.SessionId, targetArchived, preferredNext);
        }
        catch (Exception ex)
        {
            bool rolledBack = CompleteFailure(targetKey, generation);
            if (clearedGen.HasValue && openCoordinator.IsCurrent(clearedGen.Value))
            {
                onRestoreClearedSelection(targetKey, clearedGen.Value);
            }
            onStateChanged();
            return new SessionArchiveResult(
                SessionArchiveOutcome.Failed,
                Generation: generation,
                PreferredNext: preferredNext,
                ClearedSelection: clearedGen.HasValue,
                RolledBack: rolledBack,
                ErrorMessage: ex.Message);
        }

        if (timeoutMs > 0)
        {
            using var delayCts = new CancellationTokenSource();
            var delayTask = Task.Delay(timeoutMs, delayCts.Token);
            var winner = await Task.WhenAny(commitTask, delayTask);
            if (!ReferenceEquals(winner, commitTask))
            {
                SessionReadCoordinator.ObserveFaultedTask(commitTask);
                bool rolledBack = CompleteFailure(targetKey, generation);
                if (clearedGen.HasValue && openCoordinator.IsCurrent(clearedGen.Value))
                {
                    onRestoreClearedSelection(targetKey, clearedGen.Value);
                }
                onStateChanged();
                return new SessionArchiveResult(
                    SessionArchiveOutcome.TimedOut,
                    Generation: generation,
                    PreferredNext: preferredNext,
                    ClearedSelection: clearedGen.HasValue,
                    RolledBack: rolledBack,
                    ErrorMessage: targetArchived ? Strings.SessionArchiveTimeout : Strings.SessionRestoreTimeout);
            }
            delayCts.Cancel();
        }

        try
        {
            await commitTask;
            bool matched = snapshotMatchesTarget();
            CompleteSuccess(targetKey, generation, matched);
            onStateChanged();
            return new SessionArchiveResult(
                SessionArchiveOutcome.Succeeded,
                Generation: generation,
                PreferredNext: preferredNext,
                ClearedSelection: clearedGen.HasValue,
                SnapshotAlreadyMatched: matched);
        }
        catch (Exception ex)
        {
            bool rolledBack = CompleteFailure(targetKey, generation);
            if (clearedGen.HasValue && openCoordinator.IsCurrent(clearedGen.Value))
            {
                onRestoreClearedSelection(targetKey, clearedGen.Value);
            }
            onStateChanged();
            return new SessionArchiveResult(
                SessionArchiveOutcome.Failed,
                Generation: generation,
                PreferredNext: preferredNext,
                ClearedSelection: clearedGen.HasValue,
                RolledBack: rolledBack,
                ErrorMessage: ex.Message);
        }
    }
}

internal readonly record struct SessionSelectionSyncResult(int TargetIndex, bool SelectionChanged);

/// <summary>
/// Resolves the exact list index matching Core's authoritative selected session so WPF
/// <c>ListBox.SelectedItem</c> is ALWAYS reconciled back to Core truth on failure, timeout,
/// preemption, or signature-cache hit — preventing stuck selection where re-clicking the same item
/// never fires <c>SelectionChanged</c>.
/// </summary>
internal static class SessionListSelectionReconciler
{
    public static SessionSelectionSyncResult ReconcileSelectionIndex(
        IReadOnlyList<WorkspaceSessionKey?> itemKeys,
        int currentSelectedIndex,
        WorkspaceSessionKey? authoritativeSelection)
    {
        int targetIndex = -1;
        if (authoritativeSelection is { IsValid: true } auth)
        {
            for (int i = 0; i < itemKeys.Count; i++)
            {
                if (itemKeys[i] == auth)
                {
                    targetIndex = i;
                    break;
                }
            }
        }
        return new SessionSelectionSyncResult(targetIndex, currentSelectedIndex != targetIndex);
    }
}

/// <summary>
/// Reconciles an <see cref="IList"/> (such as WPF <c>ListBox.Items</c>) in-place to match
/// <paramref name="desired"/> by reference equality without calling <c>Clear()</c>, preserving
/// unchanged row controls and preventing full visual-tree teardown on every refresh.
/// </summary>
internal static class SessionListDiffReconciler
{
    public static int ReconcileInPlace<T>(IList current, IReadOnlyList<T> desired)
        where T : class
    {
        var desiredSet = new HashSet<object>(ReferenceEqualityComparer.Instance);
        for (int i = 0; i < desired.Count; i++)
        {
            desiredSet.Add(desired[i]);
        }

        for (int i = current.Count - 1; i >= 0; i--)
        {
            object? existing = current[i];
            if (existing is null || !desiredSet.Contains(existing))
            {
                current.RemoveAt(i);
            }
        }

        int reusedInPlace = 0;
        for (int i = 0; i < desired.Count; i++)
        {
            T target = desired[i];
            if (i < current.Count && ReferenceEquals(current[i], target))
            {
                reusedInPlace++;
                continue;
            }

            int existingIndex = -1;
            for (int j = i + 1; j < current.Count; j++)
            {
                if (ReferenceEquals(current[j], target))
                {
                    existingIndex = j;
                    break;
                }
            }

            if (existingIndex >= 0)
            {
                current.RemoveAt(existingIndex);
            }
            current.Insert(i, target);
        }

        while (current.Count > desired.Count)
        {
            current.RemoveAt(current.Count - 1);
        }

        return reusedInPlace;
    }
}
