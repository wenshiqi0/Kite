using System.Text.Json;
using Kite;

var mirror = new ConversationMirror();
var vault = new SecretVault(Path.Combine(Path.GetTempPath(), "kite-missing-secrets-" + Guid.NewGuid().ToString("N")));
if(vault.Read("ssh-ed25519") is not null)throw new InvalidOperationException("missing secret directory must represent first launch");
if(vault.Read("sunshine-identity") is not null)throw new InvalidOperationException("missing secret directory must represent first launch");
void Apply(string json) { using var document = JsonDocument.Parse(json); mirror.Apply(document.RootElement); }
void Check(bool condition, string message) { if(!condition)throw new InvalidOperationException(message); }
Apply("""{"context":"host-one/session-one","revision":3,"reset":true,"edits":[{"at":0,"remove":0,"items":[{"id":"one"},{"id":"two"}]}]}""");
Apply("""{"context":"host-one/session-one","revision":4,"reset":false,"edits":[{"at":1,"remove":1,"items":[{"id":"edited"}]}]}""");
Check(mirror.Items.Count == 2 && mirror.Items[1].Text("id") == "edited", "replace streamed item");
Apply("""{"context":"host-one/session-one","revision":1,"reset":true,"edits":[]}""");
Check(mirror.Items.Count == 2, "reject stale delta");
try { Apply("""{"context":"host-two/session-two","revision":5,"reset":false,"edits":[]}"""); throw new Exception("context mismatch accepted"); } catch(InvalidDataException) { }
try { Apply("""{"context":"host-one/session-one","revision":5,"reset":false,"edits":[{"at":0,"remove":1,"items":[]},{"at":9,"remove":1,"items":[]}]}"""); throw new Exception("invalid transaction accepted"); } catch(InvalidDataException) { }
Check(mirror.Items.Count == 2 && mirror.Revision == 4, "invalid edits are atomic");
Apply("""{"context":"host-two/session-two","revision":1,"reset":true,"edits":[]}""");
Check(mirror.Items.Count == 0, "clear previous host's conversation");
var viewport = Viewport.Fit(1000,1000,1920,1080);
Check(viewport.Point(500,100,1920,1080) is null, "ignore letterbox input");
Check(viewport.Point(500,500,1920,1080) == (960,540), "source-coordinate mapping");
Check(Viewport.Fit(0,0,0,0).Point(0,0,0,0) is null, "empty viewport");

// Wave 1: Unified multi-host inbox projection, badges & navigation-only targets.
using (var doc = JsonDocument.Parse("""
{
  "pending_action_count": 2,
  "unread_count": 5,
  "notification_problem": null,
  "pending_actions": [
    {
      "host_id": "h1",
      "host_label": "wen-h255",
      "session_id": "s1",
      "session_title": "Deploy",
      "provider": "codex",
      "kind": "Approval",
      "summary": "cargo test",
      "updated_ms": 100
    },
    {
      "host_id": "h2",
      "host_label": "wen-mini",
      "session_id": "s2",
      "session_title": "Design",
      "provider": "antigravity",
      "kind": "Question",
      "summary": "Choose layout?",
      "updated_ms": 200
    }
  ]
}
"""))
{
    var summary = InboxSnapshotSummary.FromSnapshot(doc.RootElement);
    Check(summary.PendingActionCount == 2 && summary.UnreadCount == 5, "parse inbox counts");
    Check(summary.PendingActions.Count == 2, "parse pending actions");
    Check(summary.PendingActions[0].Target == new InboxNavigationTarget("h1", "s1"), "pending action target is navigation-only");
    Check(Strings.InboxButtonLabel(0, 0) == Strings.InboxButton, "zero inbox badge");
    Check(Strings.InboxButtonLabel(0, 3).Contains("3"), "unread inbox badge");
    Check(Strings.InboxButtonLabel(2, 5).Contains("2"), "pending inbox badge takes priority");
    Check(Strings.InboxButtonLabel(120, 120).Contains("99+"), "inbox badge caps at 99+");
    Check(InboxProjection.DefaultFilter(1, 3) == InboxFilter.Pending, "default filter pending");
    Check(InboxProjection.DefaultFilter(0, 3) == InboxFilter.Unread, "default filter unread");
    Check(InboxProjection.DefaultFilter(0, 0) == InboxFilter.All, "default filter all");
}

using (var doc = JsonDocument.Parse("""
[
  {"id":"h1/a","host_id":"h1","host_label":"wen-h255","session_id":"s1","title":"Approval","kind":"Attention","created_ms":300,"read":false,"alerted":false,"command":"npm test","cwd":"/app","question":null},
  {"id":"h1/b","host_id":"h1","host_label":"wen-h255","session_id":"s2","title":"Done","kind":"Completed","created_ms":200,"read":false,"alerted":false,"command":null,"cwd":null,"question":null},
  {"id":"h2/c","host_id":"h2","host_label":"wen-mini","session_id":"s3","title":"Read Q","kind":"Question","created_ms":100,"read":true,"alerted":true,"command":null,"cwd":null,"question":"Proceed?"}
]
"""))
{
    var notices = doc.RootElement.Array().Select(InboxNotice.From).ToArray();
    Check(InboxProjection.FilterNotices(notices, InboxFilter.Pending).Select(n => n.Id).SequenceEqual(new[] { "h1/a", "h2/c" }), "pending filter");
    Check(InboxProjection.FilterNotices(notices, InboxFilter.Unread).Select(n => n.Id).SequenceEqual(new[] { "h1/a", "h1/b" }), "unread filter");
    Check(InboxProjection.FilterNotices(notices, InboxFilter.All).Count == 3, "all filter");
    Check(notices[0].Target == new InboxNavigationTarget("h1", "s1"), "notice target is navigation-only");
}

// Wave 1: Desktop Handoff parsing, PNG validation, and draft-only formatting.
string validPngBase64 = Convert.ToBase64String(new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01 });
using (var doc = JsonDocument.Parse($$"""
{
  "host_id": "h1",
  "available": true,
  "reason": null,
  "backend": "x11",
  "display": ":10",
  "active_window_title": "Chrome - Staging",
  "width": 1920,
  "height": 1080,
  "screenshot_png_base64": "{{validPngBase64}}",
  "screenshot_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "captured_ms": 1700000000000
}
"""))
{
    var handoff = DesktopHandoffResult.From(doc.RootElement);
    Check(handoff.Available && handoff.Width == 1920 && handoff.Height == 1080, "parse desktop handoff");
    Check(handoff.TryDecodeScreenshotPng()?.Length == 10, "decode valid PNG screenshot");
    string draftText = InboxProjection.FormatDesktopHandoffDraft("请排查此页", handoff, screenshotAttached: true);
    Check(draftText.StartsWith("请排查此页\n\n", StringComparison.Ordinal), "preserve existing user draft");
    Check(draftText.Contains("Chrome - Staging", StringComparison.Ordinal) && draftText.Contains("1920×1080", StringComparison.Ordinal), "include window and resolution");
    Check(draftText.Contains(Strings.DesktopHandoffDraftScreenshotAttached, StringComparison.Ordinal), "mention attached screenshot");
}

using (var doc = JsonDocument.Parse("""{"host_id":"h1","available":true,"backend":"x11","width":0,"height":0,"screenshot_png_base64":"bm90LWEtcG5n","captured_ms":1}"""))
{
    Check(DesktopHandoffResult.From(doc.RootElement).TryDecodeScreenshotPng() is null, "reject non-PNG payload");
}

Check(Strings.DesktopAgentStatusLabel("working", false, false, "Idle") == Strings.DesktopStatusWorking, "desktop working label");
Check(Strings.DesktopAgentStatusLabel("idle", true, false, "Waiting") == Strings.DesktopStatusApproval, "desktop approval label");
Check(Strings.DesktopAgentStatusLabel("idle", false, true, "Waiting") == Strings.DesktopStatusQuestion, "desktop question label");
Check(Strings.DesktopAgentStatusLabel("done", false, false, "Idle") == Strings.DesktopStatusCompleted, "desktop completed label");

// Wave 2: Unified Control Room, Claude usage + account_label, Git worktrees, project grouping & Herdr-free backends.
using (var doc = JsonDocument.Parse("""
{
  "connected_hosts": 2,
  "total_hosts": 3,
  "working_sessions": 2,
  "blocked_sessions": 1,
  "pending_action_count": 1,
  "unread_count": 4,
  "recommended_host_id": "h-harness",
  "hosts": [
    {
      "host_id": "h-harness",
      "host_label": "wen-h255",
      "address": "wen-h255.ts.net",
      "connection": "Connected",
      "terminal_backend": "None",
      "active_sessions": 2,
      "working_sessions": 1,
      "blocked_sessions": 0,
      "pending_action_count": 0,
      "unread_count": 1,
      "placement_score": 92,
      "telemetry": {
        "available": true,
        "sampled_at_ms": 1700000000000,
        "cpu_percent": 28.4,
        "memory_used_bytes": 17179869184,
        "memory_total_bytes": 68719476736,
        "agent_memory_used_bytes": 4294967296,
        "agent_memory_limit_bytes": 25769803776,
        "memory_pressure": "Normal",
        "can_start_agents": true,
        "cpu_temp_c": 57.0,
        "gpu_percent": 15.0,
        "gpu_temp_c": 44.0,
        "package_power_watts": 31.5,
        "profile_label": "balanced"
      },
      "account_usage_status": "Ready",
      "providers_usage": [
        {
          "provider": "claude",
          "account_label": "work-max",
          "usage": {
            "status": "Unavailable",
            "unavailable": "NoData",
            "loading": false,
            "stale": false,
            "plan": "max",
            "buckets": []
          }
        }
      ],
      "usage_updated_ms": 1700000000000
    },
    {
      "host_id": "h-hc",
      "host_label": "wen-mini",
      "address": "wen-mini.ts.net",
      "connection": "Connected",
      "terminal_backend": "HerdrCore",
      "active_sessions": 1,
      "working_sessions": 1,
      "blocked_sessions": 1,
      "pending_action_count": 1,
      "unread_count": 3,
      "placement_score": 74,
      "telemetry": null,
      "account_usage_status": "Ready",
      "providers_usage": [],
      "usage_updated_ms": null
    }
  ]
}
"""))
{
    var room = ControlRoomSummary.From(doc.RootElement);
    Check(room.ConnectedHosts == 2 && room.TotalHosts == 3 && room.RecommendedHostId == "h-harness", "control room fleet summary");
    Check(room.Hosts.Count == 2, "control room hosts count");
    Check(Strings.TerminalBackendLabel(room.Hosts[0].TerminalBackend) == Strings.TerminalBackendNone, "herdr-free backend label");
    Check(Strings.TerminalBackendLabel(room.Hosts[1].TerminalBackend) == Strings.TerminalBackendHerdrCore, "herdr-core backend label");
    Check(room.Hosts[0].ProvidersUsage[0].Provider == "claude" && room.Hosts[0].ProvidersUsage[0].AccountLabel == "work-max", "claude account label");
    Check(Strings.ProviderUsageName("claude") == "Claude" && Strings.ProviderUsageName("codex") == "Codex", "provider display names");
    string telemetryLine = room.Hosts[0].Telemetry!.FormatSummaryLine();
    Check(telemetryLine.Contains("CPU 28%", StringComparison.Ordinal) && telemetryLine.Contains("16.0/64.0 GiB", StringComparison.Ordinal) && telemetryLine.Contains("GPU 15%", StringComparison.Ordinal), "telemetry summary formatting");
}

using (var doc = JsonDocument.Parse("""
{
  "host_id": "h-harness",
  "roots": ["/work"],
  "repos": [
    {
      "repo_root": "/work/kite",
      "repo_name": "Kite",
      "worktrees": [
        {"path":"/work/kite","branch":"main","head_sha":"aaa1111","linked":false,"dirty":false,"active_session_ids":[],"write_locked_by":null},
        {"path":"/work/kite-a","branch":"feat/a","head_sha":"bbb2222","linked":true,"dirty":false,"active_session_ids":["s1"],"write_locked_by":"s1"},
        {"path":"/work/kite-d","branch":"feat/d","head_sha":"ccc3333","linked":true,"dirty":true,"active_session_ids":[],"write_locked_by":null},
        {"path":"/work/kite-c","branch":"feat/c","head_sha":"ddd4444","linked":true,"dirty":false,"active_session_ids":[],"write_locked_by":null}
      ]
    }
  ]
}
"""))
{
    var inv = WorktreeInventory.From(doc.RootElement);
    Check(inv.Repos.Count == 1 && inv.Repos[0].Worktrees.Count == 4, "parse worktree inventory");
    var wts = inv.Repos[0].Worktrees;
    Check(wts[0].RemovalAction == WorktreeRemovalAction.BlockedMain && !wts[0].CanAttemptRemoval, "block main worktree removal");
    Check(wts[1].RemovalAction == WorktreeRemovalAction.BlockedActiveSessions && !wts[1].CanAttemptRemoval, "block active-session worktree removal");
    Check(wts[2].RemovalAction == WorktreeRemovalAction.ConfirmDirty && wts[2].CanAttemptRemoval, "require confirmation on dirty worktree");
    Check(wts[3].RemovalAction == WorktreeRemovalAction.AllowDirect && wts[3].CanAttemptRemoval, "allow clean linked worktree removal");
}

var wsKiteMain = new GitWorkspaceSummary("Kite", "/work/kite", "main", false, false);
var wsKiteFeat = new GitWorkspaceSummary("Kite", "/work/kite", "feat/x", true, true);
var wsDocs = new GitWorkspaceSummary("Docs", "/work/docs", "main", false, false);
Check(wsKiteFeat.BadgeText.Contains("Kite@feat/x", StringComparison.Ordinal) && wsKiteFeat.BadgeText.Contains(Strings.WorktreeWriteLockedBadge, StringComparison.Ordinal), "git workspace badge");
var groupedSessions = ProjectGrouping.Group(
    new[] { ("1", (GitWorkspaceSummary?)wsKiteMain), ("2", null), ("3", wsDocs), ("4", wsKiteFeat) },
    Strings.ProjectGroupOther,
    item => item.Item2);
Check(groupedSessions.Count == 3 && groupedSessions[0].Title == "Kite" && groupedSessions[0].Items.Count == 2 && groupedSessions[1].Title == "Docs" && groupedSessions[2].Title == Strings.ProjectGroupOther, "project grouping order");

// Wave 3: Multi-agent workflow stages, subtask permission policy badges & cross-host session handoff.
Check(Strings.DelegationPolicyLabel("auto", true) == Strings.DelegationPolicyInheritedTurbo, "inherited turbo badge");
Check(Strings.DelegationPolicyLabel("auto", false) == Strings.DelegationPolicyAuto, "auto badge");
Check(Strings.DelegationPolicyLabel("isolated_auto", false) == Strings.DelegationPolicyIsolatedAuto, "isolated_auto badge");
Check(Strings.DelegationPolicyLabel("human_in_the_loop", false) == Strings.DelegationPolicyHitl, "human_in_the_loop badge");
Check(Strings.DelegationPolicyLabel("strict", false) == Strings.DelegationPolicyStrict, "strict badge");
Check(Strings.DelegationPolicyLabel(null, false) is null && Strings.DelegationPolicyLabel("", true) is null, "empty policy returns null");

using (var doc = JsonDocument.Parse("""{"total":4,"running":1,"waiting_approval":1,"waiting_question":0,"completed":1,"failed":1}"""))
{
    var wf = WorkflowStageSummary.From(doc.RootElement);
    Check(wf is not null && wf.Total == 4, "parse workflow summary");
    string compact = wf!.FormatCompactSummary();
    Check(compact.Contains(Strings.WorkflowStageRunning(1), StringComparison.Ordinal)
        && compact.Contains(Strings.WorkflowStageWaitingApproval(1), StringComparison.Ordinal)
        && !compact.Contains(Strings.WorkflowStageWaitingQuestion(0), StringComparison.Ordinal)
        && compact.Contains(Strings.WorkflowStageCompleted(1), StringComparison.Ordinal)
        && compact.Contains(Strings.WorkflowStageFailed(1), StringComparison.Ordinal), "workflow stage compact formatting");
}

using (var doc = JsonDocument.Parse("""
{
  "id": "delegated/h2/c1",
  "name": "Implement API",
  "task": "backend-worker",
  "machine": "wen-mini",
  "provider": "codex",
  "status": "working",
  "delegation_policy": "auto",
  "inherited_from_parent": true,
  "role": "implementer",
  "label": "wave3-backend"
}
"""))
{
    Check(SubagentDisplayInfo.PermissionBadge(doc.RootElement) == Strings.DelegationPolicyInheritedTurbo, "subagent inherited turbo badge");
    Check(SubagentDisplayInfo.FormatRoleAndLabel(doc.RootElement) == "implementer · wave3-backend", "subagent role and label");
    string caption = SubagentDisplayInfo.FormatCaption(doc.RootElement, id => Strings.ProviderUsageName(id), _ => "运行中");
    Check(caption.Contains("Implement API", StringComparison.Ordinal)
        && caption.Contains("wen-mini", StringComparison.Ordinal)
        && caption.Contains("Codex", StringComparison.Ordinal)
        && caption.Contains("implementer · wave3-backend", StringComparison.Ordinal)
        && caption.Contains($"[{Strings.DelegationPolicyInheritedTurbo}]", StringComparison.Ordinal), "subagent rich caption");
}

using (var doc = JsonDocument.Parse("""
{
  "from_host_id": "h1",
  "from_machine": "wen-h255.ts.net",
  "from_session_id": "s1",
  "from_provider": "antigravity",
  "from_title": "Wave 3 Design",
  "handed_off_at_ms": 1700000000000
}
"""))
{
    var origin = SessionHandoffOrigin.From(doc.RootElement);
    Check(origin is not null && origin.FromSessionId == "s1" && origin.FromProvider == "antigravity", "parse handoff origin");
    string badge = origin!.FormatBadgeText(_ => "wen-h255");
    Check(badge == "交接自 wen-h255 · Antigravity", "format handoff origin badge");
    Check(Strings.ProviderUsageName("pi") == "Pi", "pi provider usage name");
    Check(Strings.ProviderUsageName("PI") == "Pi", "pi provider usage name case-insensitive");
    Check(Strings.FormatHandoffOriginBadge("wen-h255", "pi") == "交接自 wen-h255 · Pi", "format pi handoff origin badge");
}

using (var doc = JsonDocument.Parse("""
{
  "source_host_id": "h1",
  "source_host_label": "wen-h255",
  "source_session_id": "s1",
  "source_provider": "antigravity",
  "title": "Wave 3 Architecture",
  "cwd": "/work/kite",
  "git_workspace": {"repo_name":"Kite","repo_root":"/work/kite","branch":"feat/wave3","linked":true,"write_locked":false},
  "git_status_summary": " M crates/kite-app/src/core.rs",
  "git_diff_stat": " 1 file changed, 12 insertions(+)",
  "recent_summary": "Design complete",
  "suggested_prompt": "Continue Wave 3 implementation.",
  "captured_ms": 1700000000000
}
"""))
{
    var brief = SessionHandoffBrief.From(doc.RootElement);
    Check(brief.SourceHostId == "h1" && brief.GitWorkspace?.Branch == "feat/wave3" && brief.SuggestedPrompt == "Continue Wave 3 implementation.", "parse session handoff brief");
}

using (var doc = JsonDocument.Parse("""{"host_id":"h2","session_id":"s2","initial_draft":"Continue Wave 3 implementation.","sent":false}"""))
{
    var res = SessionHandoffResult.From(doc.RootElement);
    Check(res.HostId == "h2" && res.SessionId == "s2" && !res.Sent && res.InitialDraft == "Continue Wave 3 implementation.", "parse session handoff draft result");
}

// Slash skill menu trigger detection, removal, ranking, and keyboard highlight stepping.
Check(SkillSlashHelper.FindTrigger("/", 1, 1) == new SlashSkillTrigger(0, 1, ""), "slash at start");
Check(SkillSlashHelper.FindTrigger("/med", 4, 4) == new SlashSkillTrigger(0, 4, "med"), "slash query at start");
Check(SkillSlashHelper.FindTrigger("帮我用 /med", 8, 8) == new SlashSkillTrigger(4, 8, "med"), "slash after whitespace");
Check(SkillSlashHelper.FindTrigger("line1\n/med", 10, 10) == new SlashSkillTrigger(6, 10, "med"), "slash after newline");
Check(SkillSlashHelper.FindTrigger("hello /med world", 10, 10) == new SlashSkillTrigger(6, 10, "med"), "slash before space");
Check(SkillSlashHelper.FindTrigger("/med", 1, 4) is null, "reject active text selection");
Check(SkillSlashHelper.FindTrigger("打开/关闭", 5, 5) is null, "reject inline CJK slash");
Check(SkillSlashHelper.FindTrigger("A/B", 3, 3) is null, "reject inline ASCII slash");
Check(SkillSlashHelper.FindTrigger("https://example.com", 19, 19) is null, "reject URL");
Check(SkillSlashHelper.FindTrigger("/home/wenshiqi", 14, 14) is null, "reject file path");
Check(SkillSlashHelper.FindTrigger("/home/wenshiqi", 5, 5) is null, "reject mid-path cursor");
Check(SkillSlashHelper.FindTrigger("/med ", 5, 5) is null, "close after trailing space");
Check(SkillSlashHelper.FindTrigger("/med\n", 5, 5) is null, "close after newline");

Check(SkillSlashHelper.RemoveTrigger("/", new SlashSkillTrigger(0, 1, "")) == new SlashRemovalResult("", 0), "remove solo slash");
Check(SkillSlashHelper.RemoveTrigger("hello /med", new SlashSkillTrigger(6, 10, "med")) == new SlashRemovalResult("hello ", 6), "remove trailing slash query");
Check(SkillSlashHelper.RemoveTrigger("/med world", new SlashSkillTrigger(0, 4, "med")) == new SlashRemovalResult("world", 0), "remove leading slash query");
Check(SkillSlashHelper.RemoveTrigger("hello /med world", new SlashSkillTrigger(6, 10, "med")) == new SlashRemovalResult("hello world", 6), "remove middle slash query without double space");

using (var doc = JsonDocument.Parse("""
[
  {"name":"aws-sso-login","description":"Used by medeo-dev","path":"/skills/aws/SKILL.md","display_name":null,"short_description":null},
  {"name":"my-medeo-helper","description":"Helper","path":"/skills/helper/SKILL.md","display_name":null,"short_description":null},
  {"name":"medeo-dev","description":"Operate infra","path":"/skills/medeo/SKILL.md","display_name":"Medeo Dev","short_description":"Operate Medeo infra"}
]
"""))
{
    var skills = doc.RootElement.Array().Select(SkillItem.FromJson).ToList();
    Check(skills[2].PresentationName == "Medeo Dev" && skills[2].PresentationDescription == "Operate Medeo infra", "skill friendly metadata");
    var filtered = SkillSlashHelper.FilterSkills(skills, "medeo");
    Check(filtered.Select(s => s.Name).SequenceEqual(new[] { "medeo-dev", "my-medeo-helper", "aws-sso-login" }), "skill ranking prioritizes name prefix");
}
Check(SkillSlashHelper.StepIndex(0, 3, -1) == 2 && SkillSlashHelper.StepIndex(2, 3, 1) == 0 && SkillSlashHelper.StepIndex(0, 0, 1) == -1, "skill highlight step wrap");
// B-1: Esc dismissal tracks all dismissed slash offsets, shifts across edits, and clears only deleted/replaced slashes.
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 0 }, "/med", 4, 4, "/med", 3, 3).SetEquals(new[] { 0 }), "dismissal survives pure cursor move");
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 0 }, "/med", 4, 4, "/meda", 5, 5).SetEquals(new[] { 0 }), "dismissal survives typing on same slash");
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 0 }, "/med", 4, 4, "", 0, 0).Count == 0, "dismissal clears when slash deleted");
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 0 }, "/med", 0, 4, "/", 1, 1).Count == 0, "dismissal clears when selection spanning slash replaced");
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 2 }, "a /med", 0, 0, "xa /med", 1, 1).SetEquals(new[] { 3 }), "dismissal shifts right on prefix insert");
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 3 }, "xa /med", 1, 1, "a /med", 0, 0).SetEquals(new[] { 2 }), "dismissal shifts left on prefix backspace");
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 3 }, "xa /med", 0, 0, "a /med", 0, 0).SetEquals(new[] { 2 }), "dismissal shifts left on prefix forward-delete");
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 0 }, "/med", 0, 0, "/new /med", 5, 5).SetEquals(new[] { 5 }), "dismissal shifts to old slash when '/new ' pasted at offset 0");
{
    // Multiple dismissed slashes in the same draft survive cursor bounces; deleting+retyping one reopens only that slash.
    var dismissed = SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 0 }, "/med", 0, 0, "/new /med", 5, 5);
    Check(dismissed.SetEquals(new[] { 5 }), "shifted old slash before second dismiss");
    var triggerNew = SkillSlashHelper.FindTrigger("/new /med", 4, 4);
    Check(triggerNew is { Start: 0, Query: "new" } && !dismissed.Contains(triggerNew.Start), "pasted '/new' triggers before second Esc");
    dismissed.Add(triggerNew!.Start);
    Check(dismissed.SetEquals(new[] { 0, 5 }), "second Esc preserves both dismissed slashes");
    dismissed = SkillSlashHelper.ReconcileDismissedSlashStarts(dismissed, "/new /med", 4, 4, "/new /med", 9, 9);
    var triggerOld = SkillSlashHelper.FindTrigger("/new /med", 9, 9);
    Check(triggerOld is { Start: 5 } && dismissed.Contains(triggerOld.Start), "bouncing to offset 9 stays dismissed");
    dismissed = SkillSlashHelper.ReconcileDismissedSlashStarts(dismissed, "/new /med", 9, 9, "/new /med", 4, 4);
    Check(dismissed.Contains(0) && dismissed.Contains(5), "bouncing back to offset 4 stays dismissed");
    dismissed = SkillSlashHelper.ReconcileDismissedSlashStarts(dismissed, "/new /med", 1, 1, "new /med", 0, 0);
    Check(dismissed.SetEquals(new[] { 4 }), "deleting first slash drops only first dismissal and shifts second");
    dismissed = SkillSlashHelper.ReconcileDismissedSlashStarts(dismissed, "new /med", 0, 0, "/new /med", 1, 1);
    Check(dismissed.SetEquals(new[] { 5 }), "retyping first slash reopens offset 0 while keeping offset 5 dismissed");
}
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 2 }, "a /med", 2, 2, "a/med", 1, 1).Count == 0, "dismissal clears when whitespace boundary before slash removed");
Check(SkillSlashHelper.ReconcileDismissedSlashStarts(new[] { 2 }, "a /med", 0, 2, "/med", 0, 0).SetEquals(new[] { 0 }), "dismissal shifts to 0 when prefix before slash deleted");
Check(SkillSlashHelper.IsDismissedSlashStillPresent("hello /med", 6) && !SkillSlashHelper.IsDismissedSlashStillPresent("hello /med", 5), "dismissed slash boundary check");

Console.WriteLine("PASS: conversation delta transactions, target isolation, viewport geometry, unified inbox, desktop handoff, control room, worktrees, workflow, session handoff & slash skills");
