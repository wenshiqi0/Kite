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
    Check(Strings.InboxButtonLabel(0, 3) == Strings.InboxButton, "§3.2 inbox badge counts pending only (ignores unread)");
    Check(Strings.InboxButtonLabel(2, 5).Contains("2"), "pending inbox badge shows pending count");
    Check(Strings.InboxButtonLabel(120, 120).Contains("99+"), "inbox badge caps at 99+");
    Check(InboxProjection.DefaultFilter(1, 3) == InboxFilter.Pending, "default filter pending");
    Check(InboxProjection.DefaultFilter(0, 3) == InboxFilter.All, "§3.2 default filter all when zero pending (no unread filter)");
    Check(InboxProjection.DefaultFilter(0, 0) == InboxFilter.All, "default filter all");
    Check(!Enum.GetNames<InboxFilter>().Contains("Unread"), "§8 Inbox has no Unread filter");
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
    Check(InboxProjection.OrderHistory(notices).Select(n => n.Id).SequenceEqual(new[] { "h1/a", "h1/b", "h2/c" }), "§2.1 notice history ordered newest first");
    Check(InboxProjection.FilterNotices(notices, InboxFilter.All).Count == 3, "all filter");
    var perSessionUnread = InboxProjection.CountUnreadBySession(notices);
    Check(perSessionUnread[("h1", "s1")] == 1 && perSessionUnread[("h1", "s2")] == 1 && !perSessionUnread.ContainsKey(("h2", "s3")), "§2.1 per-session unread counts derived from read==false notices");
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

// Unified Client Interaction Spec (§1.4, §2, §3, §4, §5) tests
// §1.4 Session status mapping
{
    var running = SessionStatusPresenter.Resolve("working", connected: true);
    Check(running.ShowDot && running.Tone == SessionStatusTone.Running && running.Label is null && running.AccessibilityName == Strings.StatusRunning, "§1.4 running shows dot only with a11y name");

    var starting = SessionStatusPresenter.Resolve("starting", connected: true);
    Check(starting.ShowDot && starting.Tone == SessionStatusTone.Running && starting.Label is null, "§1.4 starting shows dot only");

    var question = SessionStatusPresenter.Resolve("question", connected: true);
    Check(question.ShowDot && question.Tone == SessionStatusTone.Warning && question.Label == Strings.StatusWaitingQuestion, "§1.4 question shows warning dot + label");

    var approval = SessionStatusPresenter.Resolve("blocked", connected: true);
    Check(approval.ShowDot && approval.Tone == SessionStatusTone.Warning && approval.Label == Strings.StatusWaitingApproval, "§1.4 approval shows warning dot + label");

    var paused = SessionStatusPresenter.Resolve("paused", connected: true);
    Check(paused.ShowDot && paused.Tone == SessionStatusTone.Warning && paused.Label == Strings.StatusPaused, "§1.4 paused shows warning dot + label");

    var failed = SessionStatusPresenter.Resolve("failed", connected: true);
    Check(failed.ShowDot && failed.Tone == SessionStatusTone.Error && failed.Label == Strings.StatusFailed, "§1.4 failed shows error dot + label");

    var offline = SessionStatusPresenter.Resolve("working", connected: false);
    Check(!offline.ShowDot && offline.DimIcon && offline.Tone == SessionStatusTone.Muted && offline.Label == Strings.StatusOffline, "§1.4 offline dims icon with no dot + offline label");

    foreach (string normal in new[] { "done", "completed", "idle", "saved", "released", "stopped", "unknown", "" })
    {
        var st = SessionStatusPresenter.Resolve(normal, connected: true);
        Check(!st.ShowDot && st.Label is null && !st.DimIcon, $"§1.4 normal state '{normal}' shows no dot and no text");
    }
}

// §2.1 & §2.2 Session row metadata banlist, fixed height, relative time & Session Info demotion (§3.5)
using (var doc = JsonDocument.Parse("""
{
  "id": "sess-998877",
  "provider": "antigravity",
  "title": "Fix desktop rail overlap",
  "preview": "Checking trailing gutter geometry   across widths",
  "cwd": "/work/kite-wt",
  "archived": true,
  "updated_ms": 1700000000000,
  "agent_id": "agent-4455",
  "status": "done",
  "git_workspace": {
    "repo_name": "Kite",
    "repo_root": "/work/kite",
    "branch": "feat/ui-polish",
    "linked": true,
    "write_locked": true
  },
  "delegation_policy": "auto",
  "inherited_from_parent": true,
  "handoff_origin": {
    "from_host_id": "h-origin",
    "from_machine": "wen-h255.ts.net",
    "from_session_id": "s-origin",
    "from_provider": "codex",
    "from_title": "Original session",
    "handed_off_at_ms": 1699999000000
  },
  "subagents": [
    {"id": "sub-1", "name": "worker-1", "status": "working"}
  ],
  "workflow_summary": {"total": 1, "running": 1, "waiting_approval": 0, "waiting_question": 0, "completed": 0, "failed": 0}
}
"""))
{
    long nowMs = 1700000000000 + 180_000; // 3 minutes later
    var row = SessionRowPresenter.Build(doc.RootElement, "h1", "wen-mini.ts.net", connected: true, selected: false, unreadCount: 3, nowMs: nowMs);
    Check(SessionRowPresentation.DesktopRowHeight == 52.0, "§2.1 desktop fixed row height is 52");
    Check(row.Title == "Fix desktop rail overlap", "§2.2 title has no [policy] suffix and no archived prefix");
    Check(row.RelativeTime == Strings.RelativeTimeMinutes(3), "§2.1 relative time formatted");
    Check(row.Line2Text == "Checking trailing gutter geometry across widths", "§2.1 done status emits no status label on line 2");
    Check(row.HasUnread && row.UnreadCount == 3 && row.UnreadBadgeText == "3", "§2.1 unread count tracked on avatar badge");

    string combinedVisible = string.Join(" | ", row.VisibleTextSlots);
    string[] bannedTokens =
    [
        "[继承 Turbo]", "继承 Turbo", "全自动", "wen-mini", "Antigravity", "antigravity",
        "Kite@feat/ui-polish", "feat/ui-polish", "Worktree", "写入锁", "交接自", "wen-h255",
        "归档", "关联任务", "sess-998877", "agent-4455", "已完成", "已保存", "空闲"
    ];
    foreach (string banned in bannedTokens)
    {
        Check(!combinedVisible.Contains(banned, StringComparison.OrdinalIgnoreCase), $"§2.2 banned metadata '{banned}' leaked into session row: {combinedVisible}");
    }

    // Demoted metadata MUST appear in desktop hover tooltip & Session Info popover (§3.5)
    Check(row.Tooltip.Contains("wen-mini.ts.net", StringComparison.Ordinal)
        && row.Tooltip.Contains("Antigravity", StringComparison.Ordinal)
        && row.Tooltip.Contains("Kite@feat/ui-polish", StringComparison.Ordinal), "§2.2 tooltip carries demoted host/provider/project");

    var info = SessionInfoPresenter.Build(doc.RootElement, "h1", "wen-mini.ts.net", "Connected", "HerdrCore", "agent-4455", row.Status, _ => "wen-h255");
    Check(info.FullTitle == "Fix desktop rail overlap", "§3.5 session info full title");
    Check(info.Fields.Any(f => f.Label == Strings.SessionInfoFieldProvider && f.Value == "Antigravity"), "§3.5 provider field");
    Check(info.Fields.Any(f => f.Label == Strings.SessionInfoFieldHost && f.Value.Contains("wen-mini.ts.net", StringComparison.Ordinal)), "§3.5 host field");
    Check(info.Fields.All(f => f.Label != Strings.SessionInfoFieldStatus), "§3.5 empty/normal status field omitted");
    Check(info.Fields.Any(f => f.Label == Strings.SessionInfoFieldProject && f.Value.Contains("Kite@feat/ui-polish", StringComparison.Ordinal) && f.Value.Contains(Strings.WorktreeWriteLockedBadge, StringComparison.Ordinal)), "§3.5 project field");
    Check(info.Fields.Any(f => f.Label == Strings.SessionInfoFieldPolicy && f.Value == Strings.DelegationPolicyInheritedTurbo), "§3.5 policy field");
    Check(info.Fields.Any(f => f.Label == Strings.SessionInfoFieldHandoff && f.IsClickableHandoff && f.HandoffSessionId == "s-origin"), "§3.5 clickable handoff origin field");
    Check(info.DiagnosticsText.Contains("sess-998877", StringComparison.Ordinal) && info.DiagnosticsText.Contains("agent-4455", StringComparison.Ordinal), "§3.5 diagnostics contains IDs");
}

// Empty title falls back to UntitledSession (never provider text) & relative time <45s is "刚刚"
using (var doc = JsonDocument.Parse("""{"id":"s-empty","provider":"codex","title":"","preview":"","status":"working","updated_ms":1700000000000}"""))
{
    var row = SessionRowPresenter.Build(doc.RootElement, "h1", "host1", connected: true, selected: true, unreadCount: 0, nowMs: 1700000020000);
    Check(row.Title == Strings.UntitledSession, "§2.1 empty title falls back to UntitledSession");
    Check(row.RelativeTime == Strings.RelativeTimeJustNow, "§2.1 <45s displays 刚刚");
    Check(row.Line2Text == "", "§2.1 running + empty preview leaves line 2 blank");
    Check(row.Status.ShowDot && row.Status.IsRunning, "§1.4 running dot present");
}

// §2.3 Row context menu ordering
{
    var regularMenu = SessionRowPresenter.BuildContextMenu(connected: true, isArchived: false, coreStatus: "idle");
    Check(regularMenu.Select(m => m.Kind).SequenceEqual(new[]
    {
        SessionContextActionKind.Handoff,
        SessionContextActionKind.Separator,
        SessionContextActionKind.ArchiveOrRestore,
        SessionContextActionKind.Delete,
    }), "§2.3 regular row context menu exact order");
    Check(regularMenu[^1].Kind == SessionContextActionKind.Delete && regularMenu[^1].IsDestructive, "§2.3 delete is last and destructive");

    var releasedMenu = SessionRowPresenter.BuildContextMenu(connected: true, isArchived: false, coreStatus: "released");
    Check(releasedMenu.Select(m => m.Kind).SequenceEqual(new[]
    {
        SessionContextActionKind.Handoff,
        SessionContextActionKind.Resume,
        SessionContextActionKind.Separator,
        SessionContextActionKind.ArchiveOrRestore,
        SessionContextActionKind.Delete,
    }), "§2.3 released row includes Resume right after Handoff");

    var offlineArchivedMenu = SessionRowPresenter.BuildContextMenu(connected: false, isArchived: true, coreStatus: "idle");
    Check(!offlineArchivedMenu[0].IsEnabled && offlineArchivedMenu[2].Label == Strings.SessionRestoreAction, "§2.3 handoff disabled when offline/archived and archive becomes restore");
}

// §2.4 Project group other name
Check(Strings.ProjectGroupOther == "其他", "§2.4 ungrouped project group named 其他");

// §3.2 Chat header action budgets & ordering at 360 / 412 / 600 / 840 / 1280
{
    foreach (double width in new[] { 360.0, 412.0 })
    {
        var phonePlan = ChatHeaderPlanner.Plan(width, pendingCount: 2, unreadCount: 5, taskCount: 2, swarmCount: 1, hasDesktop: true, isMobile: true);
        Check(phonePlan.VisibleActions.Count <= 3, $"§3.2 phone budget <= 3 at {width}");
        Check(phonePlan.VisibleActions[^1].Kind == ChatHeaderActionKind.More, "§3.2 More always far right on phone");
        Check(phonePlan.OverflowInboxCount == 2 && phonePlan.OverflowInboxIsWarning, "§3.2 inbox overflows into More on crowded phone header");
    }

    foreach (double width in new[] { 600.0, 840.0, 1280.0 })
    {
        var deskPlan = ChatHeaderPlanner.Plan(width, pendingCount: 1, unreadCount: 3, taskCount: 2, swarmCount: 1, hasDesktop: true, isMobile: false);
        Check(deskPlan.VisibleActions.Count <= 5, $"§3.2 desktop budget <= 5 at {width}");
        Check(deskPlan.VisibleActions.Select(a => a.Kind).SequenceEqual(new[]
        {
            ChatHeaderActionKind.Inbox,
            ChatHeaderActionKind.Tasks,
            ChatHeaderActionKind.Swarm,
            ChatHeaderActionKind.Desktop,
            ChatHeaderActionKind.More,
        }), $"§3.2 desktop exact order at {width}");
        Check(!deskPlan.TwoRowHeader, $"§3.1 single-row header at {width}");
    }

    var narrowDesk = ChatHeaderPlanner.Plan(468.0, pendingCount: 0, unreadCount: 0, taskCount: 0, swarmCount: 0, hasDesktop: true, isMobile: false);
    Check(narrowDesk.TwoRowHeader, "§3.1 narrow desktop switches to two-row header");
    Check(narrowDesk.VisibleActions.Select(a => a.Kind).SequenceEqual(new[] { ChatHeaderActionKind.Desktop, ChatHeaderActionKind.More }), "§3.2 inbox hidden when count == 0");

    // §3.2: Desktop's index from the right is permanently 1 (immediately left of More at 0) across all conditional combinations.
    foreach (double width in new[] { 468.0, 600.0, 840.0, 1280.0 })
    {
        foreach (int p in new[] { 0, 2 })
        foreach (int u in new[] { 0, 4 })
        foreach (int t in new[] { 0, 3 })
        foreach (int s in new[] { 0, 1 })
        {
            var plan = ChatHeaderPlanner.Plan(width, p, u, t, s, hasDesktop: false, isMobile: false);
            Check(plan.VisibleActions.Count >= 2 && plan.VisibleActions.Count <= 5, $"§3.2 desktop action count in [2,5] at w={width}");
            int moreFromRight = plan.VisibleActions.Count - 1 - plan.VisibleActions.ToList().FindIndex(a => a.Kind == ChatHeaderActionKind.More);
            int desktopFromRight = plan.VisibleActions.Count - 1 - plan.VisibleActions.ToList().FindIndex(a => a.Kind == ChatHeaderActionKind.Desktop);
            Check(moreFromRight == 0, $"§3.2 More always at index 0 from right (w={width}, p={p}, u={u}, t={t}, s={s})");
            Check(desktopFromRight == 1, $"§3.2 Desktop permanently at index 1 from right (w={width}, p={p}, u={u}, t={t}, s={s})");
        }
    }

    // §1.5 count-badge color roles & §3.2 Tasks/Swarm selected plate only while open
    {
        var pendingAndActive = ChatHeaderPlanner.Plan(840.0, pendingCount: 2, unreadCount: 5, taskCount: 3, swarmCount: 1, hasDesktop: true);
        var inboxAction = pendingAndActive.VisibleActions.First(a => a.Kind == ChatHeaderActionKind.Inbox);
        var tasksAction = pendingAndActive.VisibleActions.First(a => a.Kind == ChatHeaderActionKind.Tasks);
        var swarmAction = pendingAndActive.VisibleActions.First(a => a.Kind == ChatHeaderActionKind.Swarm);
        Check(inboxAction.BadgeTone == CountBadgeTone.Warning, "§1.5 pending inbox badge uses Warning/OnWarning");
        Check(tasksAction.BadgeTone == CountBadgeTone.Running && !tasksAction.IsPanelOpen, "§1.5 active tasks badge uses Running/Background and §3.2 no selected plate while closed");
        Check(swarmAction.BadgeTone == CountBadgeTone.Running && !swarmAction.IsPanelOpen, "§1.5 active swarm badge uses Running/Background and §3.2 no selected plate while closed");

        var unreadOnly = ChatHeaderPlanner.Plan(840.0, pendingCount: 0, unreadCount: 4, taskCount: 2, swarmCount: 1, hasDesktop: true, tasksPanelOpen: true, swarmPanelOpen: false);
        Check(unreadOnly.VisibleActions.All(a => a.Kind != ChatHeaderActionKind.Inbox) && unreadOnly.OverflowInboxCount == 0,
            "§3.2 chat header Inbox hides when pending == 0 even if unread > 0");
        Check(unreadOnly.VisibleActions.First(a => a.Kind == ChatHeaderActionKind.Tasks).IsPanelOpen, "§3.2 Tasks shows selected plate only while panel is open");
        Check(!unreadOnly.VisibleActions.First(a => a.Kind == ChatHeaderActionKind.Swarm).IsPanelOpen, "§3.2 Swarm keeps no selected plate while closed");
    }
}

// §3.3 & §3.4 More menu bounds, ordering, icons & banlist
{
    var fullMenu = MoreMenuPlanner.BuildDesktopMenu(
        hasSession: true,
        hostConnected: true,
        isArchived: false,
        railVisible: false,
        canPause: true,
        isPaused: false,
        supportsTerminal: true,
        overflowInboxCount: 0);
    Check(MoreMenuPlanner.CountCoreExecutableItems(fullMenu) <= 8, "§3.3 More menu executable items <= 8");
    Check(MoreMenuPlanner.CountCoreGroups(fullMenu) <= 3, "§3.3 More menu groups <= 3");
    Check(fullMenu[^1].Id == MoreMenuItemId.Delete && fullMenu[^1].IsDestructive, "§3.3 Delete is always last and destructive");
    Check(fullMenu.All(e => !e.HasIcon), "§3.3 Windows system menu items consistently have no icons");
    Check(fullMenu.Select(e => e.Id).SequenceEqual(new[]
    {
        MoreMenuItemId.FindInSession,
        MoreMenuItemId.TurnsAndBookmarks,
        MoreMenuItemId.Handoff,
        MoreMenuItemId.PauseResumeAgent,
        MoreMenuItemId.TerminalOutput,
        MoreMenuItemId.ArchiveRestore,
        MoreMenuItemId.Delete,
    }), "§3.3 exact More menu ordering");

    string[] bannedMoreLabels = ["新建会话", "远程桌面", "上下分屏", "声音", "总控台", "主机设置", "连接诊断", "性能面板", "HUD"];
    foreach (var entry in fullMenu)
    {
        foreach (string banned in bannedMoreLabels)
        {
            Check(!entry.Label.Contains(banned, StringComparison.OrdinalIgnoreCase), $"§3.4 banned More menu item '{banned}' appeared in '{entry.Label}'");
        }
    }

    var railShownMenu = MoreMenuPlanner.BuildDesktopMenu(
        hasSession: true,
        hostConnected: false,
        isArchived: false,
        railVisible: true,
        canPause: false,
        isPaused: false,
        supportsTerminal: false);
    Check(railShownMenu.All(e => e.Id != MoreMenuItemId.TurnsAndBookmarks), "§4.2 TurnsAndBookmarks hidden when rail visible");
    Check(railShownMenu.All(e => e.Id != MoreMenuItemId.PauseResumeAgent && e.Id != MoreMenuItemId.TerminalOutput), "§3.3 unsupported capabilities hidden");
    Check(!railShownMenu.First(e => e.Id == MoreMenuItemId.Handoff).IsEnabled, "§3.3 handoff disabled when host disconnected");
}

// §4.1–§4.4 Rail zero-overlap geometry sweep (400..1400 step 20), hysteresis, tick specs & preview card centering
{
    for (int width = 400; width <= 1400; width += 20)
    {
        var geom = TurnRailGeometry.Compute(width, 720, turnCount: 10, previouslyVisible: width < 420);
        Check(geom.RailVisible, $"§4.1 rail visible at width={width} (with hysteresis at 400)");
        Check(geom.TrailingPadding == 44.0, $"§4.1 trailing padding == 44 at width={width}");
        Check(geom.RailClearance >= 12.0 - 1e-6, $"§4.1 invariant rail.minX - content.maxX >= 12 failed at width={width}: got {geom.RailClearance}");
        Check(geom.AssistantBubbleMaxWidth <= 640.0 && geom.AssistantBubbleMaxWidth <= geom.ContentWidth + 1e-6, $"§5.1 assistant bubble max 640 at width={width}");
        Check(geom.UserBubbleMaxWidth <= 340.0 && geom.UserBubbleMaxWidth <= geom.ContentWidth * 0.85 + 1e-6, $"§5.1 user bubble max 340 with 15% clearance at width={width}");
        if (width >= 880)
        {
            Check(Math.Abs(geom.ContentWidth - 820.0) < 1e-6, $"§5.1 content column caps at 820 at width={width}");
        }

        // Preview card checks for every visible tick
        for (int idx = 0; idx < 10; idx++)
        {
            double tickY = TurnRailGeometry.ComputeTickCenterY(idx, 10, geom.RailTop, geom.RailBottom, geom.TickPitch);
            var card = TurnRailGeometry.ComputePreviewCardRect(width, 720, geom.RailMinX, tickY, cardHeight: 112);
            Check(card.Left >= 8.0 && card.Right <= width - 8.0 && card.Top >= 8.0 && card.Bottom <= 720 - 8.0, $"§4.4 preview card inside viewport at width={width}, tick={idx}");
            Check(geom.RailMinX - card.Right >= 8.0 - 1e-6, $"§4.4 preview card 8px left of rail at width={width}");
            if (!card.IsClamped)
            {
                Check(Math.Abs(card.CenterY - tickY) <= 0.5, $"§4.4 unclamped preview card centered on hovered tick at width={width}, tick={idx}");
            }
        }
    }

    // Hysteresis around 400–420
    Check(!TurnRailGeometry.Compute(419, 600, 5, previouslyVisible: false).RailVisible, "§4.2 hidden at 419 when previously hidden");
    Check(TurnRailGeometry.Compute(419, 600, 5, previouslyVisible: false).TrailingPadding == 16.0, "§4.1 hidden trailing padding is 16");
    Check(TurnRailGeometry.Compute(420, 600, 5, previouslyVisible: false).RailVisible, "§4.2 shows at 420");
    Check(TurnRailGeometry.Compute(400, 600, 5, previouslyVisible: true).RailVisible, "§4.2 stays visible at 400 when previously visible");
    Check(!TurnRailGeometry.Compute(399, 600, 5, previouslyVisible: true).RailVisible, "§4.2 hides below 400");
    Check(TurnRailGeometry.Compute(399, 600, 5, previouslyVisible: true).TrailingPadding == 16.0, "§4.1 trailing padding returns to 16 below 400");
    Check(!TurnRailGeometry.Compute(800, 600, 2, previouslyVisible: false).RailVisible, "§4.2 hides with < 3 turns");
    Check(!TurnRailGeometry.Compute(800, 239, 10, previouslyVisible: false).RailVisible, "§4.2 hides with height < 240");

    // Tick specs (§4.3)
    Check(TurnRailGeometry.ResolveTickVisual(false, false, false, false) == new TurnTickSpec(8, 2, 1, TurnTickColorRole.Outline), "§4.3 normal tick 8w Outline");
    Check(TurnRailGeometry.ResolveTickVisual(false, false, false, true) == new TurnTickSpec(8, 2, 1, TurnTickColorRole.Muted), "§4.3 normal rail-hovered tick 8w Muted");
    Check(TurnRailGeometry.ResolveTickVisual(false, true, false, false) == new TurnTickSpec(12, 2, 1, TurnTickColorRole.Link), "§4.3 bookmarked tick 12w Link (not orange)");
    Check(TurnRailGeometry.ResolveTickVisual(true, false, false, false) == new TurnTickSpec(16, 2, 1, TurnTickColorRole.Text), "§4.3 current tick 16w Text");
    Check(TurnRailGeometry.ResolveTickVisual(true, true, false, false) == new TurnTickSpec(16, 2, 1, TurnTickColorRole.Link), "§4.3 current+bookmarked tick 16w Link");
    Check(TurnRailGeometry.ResolveTickVisual(false, false, true, true) == new TurnTickSpec(16, 2, 1, TurnTickColorRole.Text), "§4.3 hovered tick 16w Text");
    Check(TurnRailGeometry.ResolveTickPitch(14, 400) == 10.0 && TurnRailGeometry.ResolveTickPitch(15, 400) == 7.0, "§4.3 pitch 10 for <=14 turns else 7");
    Check(TurnRailGeometry.PreviewOpenDelayMs == 120 && TurnRailGeometry.PreviewCloseDelayMs == 200, "§4.4 preview timings 120ms open / 200ms close");
}

// §4.1.4 Turn index, bookmarks & §5.4 Find engine
using (var doc = JsonDocument.Parse("""
[
  {"id":"sys","role":"User","intermediate":false,"blocks":[{"Text":{"text":"# AGENTS.md instructions\n<INSTRUCTIONS>ignore me</INSTRUCTIONS>"}}]},
  {"id":"u1","role":"User","intermediate":false,"blocks":[{"Text":{"text":"First question about alpha"}}]},
  {"id":"t1","role":"Tool","intermediate":false,"blocks":[{"Tool":{"tool":{"name":"shell","label":"Run test","summary":"alpha tool","arguments":"","output":"ok","complete":true,"failed":false}}}]},
  {"id":"a1i","role":"Assistant","intermediate":true,"blocks":[{"Text":{"text":"Working on alpha..."}}]},
  {"id":"a1f","role":"Assistant","intermediate":false,"blocks":[{"Text":{"text":"Final answer for first turn"}}]},
  {"id":"u2","role":"User","intermediate":false,"blocks":[{"Text":{"text":"Second question"}}]},
  {"id":"a2","role":"Assistant","intermediate":false,"blocks":[{"Text":{"text":"Second answer mentions Alpha"}}]},
  {"id":"u3","role":"User","intermediate":false,"blocks":[{"Text":{"text":"Third question"}}]}
]
"""))
{
    var items = doc.RootElement.Array().ToList();
    var turns = ChatTurnIndex.Build(items);
    Check(turns.Count == 3, "§4.1.4 global instructions and tool items excluded from turn index");
    Check(turns[0].Id == "u1" && turns[0].Ordinal == 1 && turns[0].AnswerPreview == "Final answer for first turn", "§4.1.4 prefers formal assistant answer over intermediate");
    Check(turns[2].Id == "u3" && turns[2].AnswerPreview == "", "§4.1.4 turn without reply has empty answer preview");
    Check(ChatTurnIndex.TurnIdContaining("a1f", items, turns) == "u1", "§4.1.4 TurnIdContaining maps assistant row to owning user turn");

    // Local bookmark store persistence round-trip
    string bmPath = Path.Combine(Path.GetTempPath(), "kite-bm-test-" + Guid.NewGuid().ToString("N") + ".json");
    try
    {
        var store = new ChatBookmarkStore(bmPath);
        Check(store.Toggle("h1/s1", "u2") && store.IsBookmarked("h1/s1", "u2"), "bookmark add");
        var reloaded = new ChatBookmarkStore(bmPath);
        Check(reloaded.IsBookmarked("h1/s1", "u2") && !reloaded.IsBookmarked("h1/s1", "u1"), "bookmark persisted locally by stable turn ID");
        Check(!reloaded.Toggle("h1/s1", "u2") && !reloaded.IsBookmarked("h1/s1", "u2"), "bookmark toggle remove");
    }
    finally
    {
        if (File.Exists(bmPath)) File.Delete(bmPath);
    }

    // Find engine (§4.1.4 & §5.4)
    Check(ChatFindEngine.DesktopFindBarRowCount == 1, "§5.4 desktop find bar is single row");
    var matchesNoTools = ChatFindEngine.Search(items, "alpha", includeTools: false);
    Check(matchesNoTools.Select(m => m.ItemId).SequenceEqual(new[] { "a2", "a1i", "u1" }), "§4.1.4 find returns newest-to-oldest and skips tools/global instructions");
    var matchesWithTools = ChatFindEngine.Search(items, "alpha", includeTools: true);
    Check(matchesWithTools.Select(m => m.ItemId).SequenceEqual(new[] { "a2", "a1i", "t1", "u1" }), "§4.1.4 includeTools adds matching tool rows");
    var prepended = ChatFindEngine.FindNewestPrependedMatch(items, new HashSet<string> { "u1", "t1" }, "alpha", includeTools: false);
    Check(prepended?.ItemId == "u1", "§4.1.4 load-older-and-continue targets newest match strictly within newly prepended items");
}

// §4.1.4 ConversationMirror head-prepend tracking excludes concurrent tail appends from LoadOlderForFind
{
    var prependMirror = new ConversationMirror();
    void ApplyPrepend(string json) { using var d = JsonDocument.Parse(json); prependMirror.Apply(d.RootElement); }
    ApplyPrepend("""{"context":"h1/s1","revision":1,"reset":true,"edits":[{"at":0,"remove":0,"items":[{"id":"m2","role":"User","blocks":[{"Text":{"text":"hello"}}]}]}]}""");
    Check(prependMirror.LastPrependedItemIds.Count == 0, "reset is not a head prepend");
    ApplyPrepend("""{"context":"h1/s1","revision":2,"reset":false,"edits":[{"at":1,"remove":0,"items":[{"id":"m3-tail","role":"Assistant","blocks":[{"Text":{"text":"alpha tail stream"}}]}]}]}""");
    Check(prependMirror.LastPrependedItemIds.Count == 0, "concurrent tail append is not classified as head prepend");
    ApplyPrepend("""{"context":"h1/s1","revision":3,"reset":false,"edits":[{"at":0,"remove":0,"items":[{"id":"m0-old","role":"User","blocks":[{"Text":{"text":"older alpha match"}}]},{"id":"m1-old","role":"Assistant","blocks":[{"Text":{"text":"no match"}}]}]}]}""");
    Check(prependMirror.LastPrependedItemIds.SetEquals(new[] { "m0-old", "m1-old" }), "head splice records exact prepended item IDs");
    var found = ChatFindEngine.FindNewestPrependedMatch(prependMirror.Items, prependMirror.LastPrependedItemIds, "alpha", includeTools: false);
    Check(found?.ItemId == "m0-old", "§4.1.4 load-older-and-continue ignores tail stream match and jumps to newly prepended match");
}

// §4.4 Plain-text turn previews strip Markdown syntax (headings, emphasis, backticks, lists/quotes, links keeping text)
using (var doc = JsonDocument.Parse("""
[
  {"id":"md-u1","role":"User","intermediate":false,"blocks":[{"Text":{"text":"### Check **header density** in `ChatPane.swift`"}}]},
  {"id":"md-a1","role":"Assistant","intermediate":false,"blocks":[{"Text":{"text":"> - Updated **顶栏密度** and _italic_ with `my_var_name` per [设计规范](https://example.com/spec)\n1. Keep snake_case_id intact\n```csharp\nvar ok = true;\n```"}}]}
]
"""))
{
    var mdTurns = ChatTurnIndex.Build(doc.RootElement.Array().ToList());
    Check(mdTurns.Count == 1, "markdown turn indexed");
    Check(mdTurns[0].QuestionPreview == "Check header density in ChatPane.swift", $"§4.4 question preview stripped markdown: '{mdTurns[0].QuestionPreview}'");
    Check(!mdTurns[0].AnswerPreview.Contains("###", StringComparison.Ordinal)
        && !mdTurns[0].AnswerPreview.Contains("**", StringComparison.Ordinal)
        && !mdTurns[0].AnswerPreview.Contains('`')
        && !mdTurns[0].AnswerPreview.Contains("https://example.com", StringComparison.Ordinal)
        && mdTurns[0].AnswerPreview.Contains("顶栏密度", StringComparison.Ordinal)
        && mdTurns[0].AnswerPreview.Contains("italic", StringComparison.Ordinal)
        && mdTurns[0].AnswerPreview.Contains("my_var_name", StringComparison.Ordinal)
        && mdTurns[0].AnswerPreview.Contains("设计规范", StringComparison.Ordinal)
        && mdTurns[0].AnswerPreview.Contains("snake_case_id", StringComparison.Ordinal),
        $"§4.4 answer preview stripped markdown while keeping link text & identifiers: '{mdTurns[0].AnswerPreview}'");
}

// §4.4 Sanitizer CommonMark edge cases, turn boundary preservation, literal attachments & bounded O(n) safety
using (var doc = JsonDocument.Parse("""
[
  {"id":"b-u1","role":"User","intermediate":false,"blocks":[{"Text":{"text":"Turn one"}}]},
  {"id":"b-a1","role":"Assistant","intermediate":false,"blocks":[{"Text":{"text":"Answer one"}}]},
  {"id":"b-u2","role":"User","intermediate":false,"blocks":[{"Text":{"text":"![](img.png)"}}]},
  {"id":"b-a2","role":"Assistant","intermediate":false,"blocks":[{"Text":{"text":"Answer two belongs to turn two"}}]},
  {"id":"b-u3","role":"User","intermediate":false,"blocks":[{"Attachment":{"file":{"id":"f1","name":"__init__.py","mime":"text/x-python"}}}]},
  {"id":"b-a3","role":"Assistant","intermediate":false,"blocks":[{"Text":{"text":"Inspect `__init__.py` and `a * b * c` plus 2 * 3"}}]}
]
"""))
{
    var edgeTurns = ChatTurnIndex.Build(doc.RootElement.Array().ToList());
    Check(edgeTurns.Count == 3, "§4.4 syntax-only image markdown preserves turn boundary");
    Check(edgeTurns[0].AnswerPreview == "Answer one", "§4.4 turn 2 reply must not overwrite turn 1 answer");
    Check(edgeTurns[1].Id == "b-u2" && edgeTurns[1].QuestionPreview == "" && edgeTurns[1].AnswerPreview == "Answer two belongs to turn two", "§4.4 empty sanitized turn keeps its own answer");
    Check(edgeTurns[2].QuestionPreview == "__init__.py", $"§4.4 literal attachment filename not mangled: '{edgeTurns[2].QuestionPreview}'");
    Check(edgeTurns[2].AnswerPreview == "Inspect __init__.py and a * b * c plus 2 * 3", $"§4.4 code spans & literal math preserved: '{edgeTurns[2].AnswerPreview}'");
}
{
    Check(ChatTurnIndex.StripMarkdown("```ChatPane.swift```") == "ChatPane.swift", "§4.4 inline triple-backtick span is not treated as fence");
    Check(ChatTurnIndex.StripMarkdown("[Swift](https://en.wikipedia.org/wiki/Swift_(programming_language))") == "Swift", "§4.4 balanced URL parentheses");
    Check(ChatTurnIndex.StripMarkdown("[![Build](a.svg)](ci)") == "Build", "§4.4 nested linked image");
    Check(ChatTurnIndex.StripMarkdown("[Report](https://example.com/very-long-truncated") == "Report", "§4.4 truncated link drops unclosed destination");
    Check(ChatTurnIndex.StripMarkdown("- ### Heading") == "Heading", "§4.4 nested block prefixes stripped");
    Check(ChatTurnIndex.StripMarkdown("[Guide][id]\n\n[id]: https://host/path \"Spec\"") == "Guide", "§4.4 reference link definitions stripped without URL leak");
    Check(ChatTurnIndex.StripMarkdown("**first\nsecond** and *alpha\nbeta*") == "first second and alpha beta", "§4.4 multiline paired emphasis stripped");

    // Bounded linear O(n) safety on 500KB input and adversarial unmatched brackets
    string huge = new string('[', 2000) + new string('a', 500_000);
    string hugePreview = ChatTurnIndex.CollapsedPreview(huge, 80);
    Check(hugePreview.Length <= 81 && hugePreview.EndsWith('…'), "§4.4 huge & unmatched-bracket input handled in bounded linear time");
}

// §5.5 Composer primary action button state machine
Check(ComposerActionState.Resolve(connected: true, hasAgent: true, hasPayload: true, isSending: false, isAgentRunning: false) == ComposerActionMode.SendEnabled, "§5.5 orange send enabled with payload");
Check(ComposerActionState.Resolve(connected: true, hasAgent: true, hasPayload: false, isSending: false, isAgentRunning: true) == ComposerActionMode.InterruptRunning, "§5.5 Link interrupt square in-place when empty draft and running");
Check(ComposerActionState.Resolve(connected: true, hasAgent: true, hasPayload: false, isSending: false, isAgentRunning: false) == ComposerActionMode.SendDisabled, "§5.5 disabled when empty and idle");
Check(ComposerActionState.Resolve(connected: false, hasAgent: true, hasPayload: true, isSending: false, isAgentRunning: false) == ComposerActionMode.SendDisabled, "§5.5 disabled when disconnected");

// B-1 (§4.1.4): FindLoadOlderTracker lifecycle across async failure, empty page, concurrent tail streaming, retry & ordinary paging
{
    var tracker = new FindLoadOlderTracker();

    // (a) Async history failure without conversation_revision bump clears intent so later retry/ordinary paging never jumps.
    long g1 = tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 10);
    tracker.OnRpcCompleted(g1, historyLoading: true, historyFailed: false, snapshotConversationRevision: 10);
    Check(tracker.IsPending && tracker.ActiveIntent?.ObservedLoading == true, "B-1 intent armed while async history loads");
    tracker.OnSnapshotState("h1/s1", snapshotConversationRevision: 10, historyLoading: false, historyFailed: true, hasOlder: true);
    Check(!tracker.IsPending, "B-1 async history failure without revision bump clears pending intent");
    var afterFailPrepend = tracker.OnConversationDelta("h1/s1", newConversationRevision: 11, wasReset: false, new HashSet<string> { "old-1" }, historyStillLoading: false);
    Check(!afterFailPrepend.Consumed && afterFailPrepend.MatchedIntent is null, "B-1 subsequent retry/manual page-up does not hijack scroll");

    // (b) Async empty page (loading true -> false without revision bump) clears intent immediately.
    long g2 = tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 11);
    tracker.OnRpcCompleted(g2, historyLoading: true, historyFailed: false, snapshotConversationRevision: 11);
    tracker.OnSnapshotState("h1/s1", snapshotConversationRevision: 11, historyLoading: false, historyFailed: false, hasOlder: true);
    Check(!tracker.IsPending, "B-1 async empty page without revision bump clears pending intent");

    // (c) Concurrent tail stream bumps revision while loading, then sync_history finishes empty -> OnSnapshotState clears intent!
    long g3 = tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 11);
    tracker.OnRpcCompleted(g3, historyLoading: true, historyFailed: false, snapshotConversationRevision: 11);
    var tailWhileLoading = tracker.OnConversationDelta("h1/s1", newConversationRevision: 12, wasReset: false, new HashSet<string>(), historyStillLoading: true);
    Check(!tailWhileLoading.Consumed && tracker.IsPending, "B-1 concurrent tail stream while loading keeps intent alive");
    tracker.OnSnapshotState("h1/s1", snapshotConversationRevision: 12, historyLoading: false, historyFailed: false, hasOlder: true);
    Check(!tracker.IsPending, "B-1 empty page completion clears intent even after concurrent tail stream bumped revision");

    // (d) Concurrent tail stream while loading, followed by genuine head prepend -> resolves ONCE and clears.
    long g4 = tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 12);
    tracker.OnRpcCompleted(g4, historyLoading: true, historyFailed: false, snapshotConversationRevision: 12);
    var tailDelta = tracker.OnConversationDelta("h1/s1", newConversationRevision: 13, wasReset: false, new HashSet<string>(), historyStillLoading: true);
    Check(!tailDelta.Consumed && tracker.IsPending, "B-1 tail delta does not consume intent");
    var prependDelta = tracker.OnConversationDelta("h1/s1", newConversationRevision: 14, wasReset: false, new HashSet<string> { "old-a", "old-b" }, historyStillLoading: false);
    Check(prependDelta.Consumed && prependDelta.MatchedIntent?.RequestGeneration == g4 && prependDelta.PendingPrependJump?.RequestGeneration == g4 && prependDelta.PrependedItemIds!.SetEquals(new[] { "old-a", "old-b" }), "B-1 genuine head prepend resolves bound intent once");
    Check(!tracker.IsPending && tracker.PendingPrependJump is not null, "B-1 RPC intent cleared and PendingPrependJump stored until search completes");
    Check(tracker.TryConsumePendingPrependJump(g4, "h1/s1", "alpha", currentIncludeTools: false), "B-1 PendingPrependJump consumes once");
    Check(!tracker.TryConsumePendingPrependJump(g4, "h1/s1", "alpha", currentIncludeTools: false), "B-1 PendingPrependJump cannot be consumed twice");
    var secondPrepend = tracker.OnConversationDelta("h1/s1", newConversationRevision: 15, wasReset: false, new HashSet<string> { "older-c" }, historyStillLoading: false);
    Check(!secondPrepend.Consumed && secondPrepend.MatchedIntent is null, "B-1 later manual page-up is never hijacked");

    // (e) Synchronous no-op OnRpcCompleted (loading == false) clears intent; Cancel() clears intent; reset clears intent.
    long g5 = tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 15);
    tracker.OnRpcCompleted(g5, historyLoading: false, historyFailed: false, snapshotConversationRevision: 15);
    Check(!tracker.IsPending, "B-1 synchronous no-op clears intent");

    long g6 = tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 15);
    tracker.OnRpcCompleted(g6, historyLoading: true, historyFailed: false, snapshotConversationRevision: 15);
    tracker.Cancel();
    Check(!tracker.IsPending, "B-1 ordinary scroll-up / retry / query change Cancel() clears intent");

    long g7 = tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 15);
    tracker.OnRpcCompleted(g7, historyLoading: true, historyFailed: false, snapshotConversationRevision: 15);
    var resetOutcome = tracker.OnConversationDelta("h1/s1", newConversationRevision: 16, wasReset: true, new HashSet<string> { "x" }, historyStillLoading: false);
    Check(resetOutcome.Consumed && resetOutcome.MatchedIntent is null && !tracker.IsPending, "B-1 conversation reset clears intent without jumping");
}

using (var doc = JsonDocument.Parse("""
[
  {"name":"exec_command","label":"test","summary":"","arguments":"cargo test --secret","complete":true,"failed":true},
  {"name":"exec","label":"script","summary":"检查聊天布局","arguments":"text(private)","complete":false},
  {"name":"Run echo private","label":"unrecognized","summary":"","arguments":"private","complete":true}
]
"""))
{
    var tools = doc.RootElement.Array().ToArray();
    Check(ToolActivity.Title(ToolActivity.Current(tools)) == "检查聊天布局", "current tool explains its purpose");
    Check(ToolActivity.Title(ToolActivity.Current([tools[0], tools[2]])) == "运行测试", "failed call leads completed calls");
    Check(ToolActivity.Title(tools[2]) == "使用工具", "opaque tool name and arguments stay in details");
}

// B-2 (§6.1 / §5.2): Lazy tool-call detail/attachment loading decoupled from tool-group expansion
using (var doc = JsonDocument.Parse("""
[
  {"name":"shell","label":"Run tests","summary":"running","arguments":"","arguments_file_id":"arg-run","output":"","output_file_id":"out-run","complete":false,"failed":false},
  {"name":"shell","label":"Build","summary":"failed","arguments":"","arguments_file_id":"arg-fail","output":"","output_file_id":"out-fail","complete":true,"failed":true}
]
"""))
{
    var tools = doc.RootElement.Array().ToArray();
    Check(ToolCallDetailLoader.ShouldToolGroupExpandByDefault(anyRunning: true, anyFailed: false), "B-2 outer running tool group may expand to list calls");
    Check(ToolCallDetailLoader.ShouldToolGroupExpandByDefault(anyRunning: false, anyFailed: true), "B-2 outer failed tool group may expand to list calls");
    Check(!ToolCallDetailLoader.ShouldToolGroupExpandByDefault(anyRunning: false, anyFailed: false), "B-2 completed tool group collapses by default");
    Check(!ToolCallDetailLoader.ShouldToolCallExpandByDefault, "B-2 individual tool call MUST start collapsed even when running/failed");

    int fetchCalls = 0;
    var fetchedIds = new List<string>();
    Task<string> FakeFetch(string id)
    {
        fetchCalls++;
        fetchedIds.Add(id);
        return Task.FromResult("payload:" + id);
    }

    // Simulating initial render of running & failed tool calls: zero fetches occur before explicit expand.
    var runningLoader = new ToolCallDetailLoader();
    var failedLoader = new ToolCallDetailLoader();
    Check(!runningLoader.IsLoaded && !failedLoader.IsLoaded && fetchCalls == 0, "B-2 initial render of running/failed tool calls performs 0 attachment fetches");

    // Explicit user expand fetches on demand and caches across subsequent expands.
    var firstExpand = await runningLoader.ExpandAndLoadAsync(tools[0], FakeFetch);
    Check(firstExpand.Succeeded && firstExpand.Text == "payload:arg-run\npayload:out-run" && fetchCalls == 2, "B-2 explicit expand fetches arguments_file_id and output_file_id on demand");
    Check(fetchedIds.SequenceEqual(new[] { "arg-run", "out-run" }), "B-2 fetched exact file IDs for expanded call only");
    var secondExpand = await runningLoader.ExpandAndLoadAsync(tools[0], FakeFetch);
    Check(secondExpand.Succeeded && secondExpand.Text == firstExpand.Text && fetchCalls == 2, "B-2 second expand reuses cached details without refetching");

    // Failure allows retry on subsequent explicit expand.
    int attempt = 0;
    var failResult = await failedLoader.ExpandAndLoadAsync(tools[1], id =>
    {
        attempt++;
        return Task.FromException<string>(new IOException("network"));
    });
    Check(!failResult.Succeeded && !failedLoader.IsLoaded && failResult.Text == Strings.ToolDetailsLoadFailed && attempt == 1, "B-2 failed detail load leaves loader retryable");
    var retryResult = await failedLoader.ExpandAndLoadAsync(tools[1], FakeFetch);
    Check(retryResult.Succeeded && failedLoader.IsLoaded && retryResult.Text == "payload:arg-fail\npayload:out-fail", "B-2 explicit re-expand retries and succeeds after failure");
}

// B-3 (sessions-and-providers.md:124): Global AGENTS.md envelope renders folded "已加载全局指令" notice while TurnIndex & Find exclude it
using (var doc = JsonDocument.Parse("""
[
  {"id":"g1","role":"User","intermediate":false,"blocks":[{"Text":{"text":"# AGENTS.md instructions\n\n<INSTRUCTIONS>\nAlways run tests.\n</INSTRUCTIONS>"}}]},
  {"id":"g2","role":"User","intermediate":false,"blocks":[{"Text":{"text":"# AGENTS.md instructions\n\n<INSTRUCTIONS>\nRules.\n</INSTRUCTIONS>\n<environment_context>\n<cwd>/work/Kite</cwd>\n</environment_context>"}}]},
  {"id":"g-nonmatch","role":"User","intermediate":false,"blocks":[{"Text":{"text":"# AGENTS.md instructions for /work/Kite\n<INSTRUCTIONS>\nNot exact global header.\n</INSTRUCTIONS>"}}]},
  {"id":"sk1","role":"User","intermediate":false,"blocks":[{"SkillContext":{"name":"review","path":"/skills/review/SKILL.md","content":"Review steps"}}]},
  {"id":"u1","role":"User","intermediate":false,"blocks":[{"Text":{"text":"Hello Kite"}}]}
]
"""))
{
    var items = doc.RootElement.Array().ToList();
    var globalClass = ChatItemPresentation.Classify(items[0]);
    Check(globalClass.Kind == ChatItemRenderKind.GlobalInstructionsNotice && globalClass.NoticeText == Strings.GlobalInstructionsLoaded && Strings.GlobalInstructionsLoaded == "已加载全局指令",
        "B-3 global AGENTS.md envelope classifies as folded 已加载全局指令 notice (not dropped)");
    var globalWithEnvClass = ChatItemPresentation.Classify(items[1]);
    Check(globalWithEnvClass.Kind == ChatItemRenderKind.GlobalInstructionsNotice,
        "B-3 global AGENTS.md envelope with trailing environment_context classifies as GlobalInstructionsNotice");
    var nonMatchClass = ChatItemPresentation.Classify(items[2]);
    Check(nonMatchClass.Kind == ChatItemRenderKind.UserBubble,
        "B-3 non-exact header '# AGENTS.md instructions for ...' is NOT folded as global instructions");
    var skillClass = ChatItemPresentation.Classify(items[3]);
    Check(skillClass.Kind == ChatItemRenderKind.SkillContextCard, "B-3 SkillContext-only item classifies as collapsed SkillContextCard");
    var userClass = ChatItemPresentation.Classify(items[4]);
    Check(userClass.Kind == ChatItemRenderKind.UserBubble, "B-3 normal user message classifies as UserBubble");

    var strictItems = new[] { items[0], items[1], items[3], items[4] };
    var turns = ChatTurnIndex.Build(strictItems);
    Check(turns.Count == 1 && turns[0].Id == "u1", "B-3 TurnIndex excludes global instructions and SkillContext-only items");
    Check(ChatFindEngine.Search(strictItems, "AGENTS.md", includeTools: false).Count == 0
        && ChatFindEngine.Search(strictItems, "AGENTS.md", includeTools: true).Count == 0
        && ChatFindEngine.Search(strictItems, "INSTRUCTIONS", includeTools: true).Count == 0,
        "B-3 ChatFindEngine excludes global instructions envelope under both includeTools=false and true");
}

// B-4 (§4.1.4): Off-UI-thread debounced/coalesced ChatFindController over immutable snapshots with cancellation & staleness guards
{
    var snapMirror = new ConversationMirror();
    using (var d1 = JsonDocument.Parse("""{"context":"h1/s1","revision":1,"reset":true,"edits":[{"at":0,"remove":0,"items":[{"id":"m1","role":"User","blocks":[{"Text":{"text":"alpha one"}}]},{"id":"m2","role":"Assistant","blocks":[{"Text":{"text":"alpine and alpha two"}}]}]}]}"""))
        snapMirror.Apply(d1.RootElement);
    var frozenSnap1 = snapMirror.ImmutableSnapshot;
    using (var d2 = JsonDocument.Parse("""{"context":"h1/s1","revision":2,"reset":false,"edits":[{"at":2,"remove":0,"items":[{"id":"m3","role":"Assistant","blocks":[{"Text":{"text":"alpha three streamed"}}]}]}]}"""))
        snapMirror.Apply(d2.RootElement);
    Check(frozenSnap1.Count == 2 && snapMirror.ImmutableSnapshot.Count == 3, "B-4 ConversationMirror.ImmutableSnapshot is isolated from subsequent mirror edits");

    using var findCtrl = new ChatFindController(inputDebounceMs: 30, passiveCoalesceMs: 35);

    // (a) Rapid typing cancels earlier debounced queries and delivers only final query result.
    var deliveredTyping = new List<ChatFindSearchResult>();
    var finalTypingDone = new TaskCompletionSource<ChatFindSearchResult>(TaskCreationOptions.RunContinuationsAsynchronously);
    void OnTyping(ChatFindSearchResult r)
    {
        lock (deliveredTyping) { deliveredTyping.Add(r); }
        if (r.Query == "alpha") finalTypingDone.TrySetResult(r);
    }

    var snap2 = snapMirror.ImmutableSnapshot;
    _ = findCtrl.ScheduleSearchAsync("h1/s1", 2, snap2, "a", false, navigateToFirst: true, immediate: false, passiveCoalesced: false, OnTyping);
    _ = findCtrl.ScheduleSearchAsync("h1/s1", 2, snap2, "al", false, navigateToFirst: true, immediate: false, passiveCoalesced: false, OnTyping);
    _ = findCtrl.ScheduleSearchAsync("h1/s1", 2, snap2, "alp", false, navigateToFirst: true, immediate: false, passiveCoalesced: false, OnTyping);
    _ = findCtrl.ScheduleSearchAsync("h1/s1", 2, snap2, "alpha", false, navigateToFirst: true, immediate: false, passiveCoalesced: false, OnTyping);

    var typingCompleted = await Task.WhenAny(finalTypingDone.Task, Task.Delay(3000));
    Check(typingCompleted == finalTypingDone.Task, "B-4 debounced final typing search completes asynchronously");
    await Task.Delay(60);
    lock (deliveredTyping)
    {
        Check(deliveredTyping.Count == 1 && deliveredTyping[0].Query == "alpha" && deliveredTyping[0].Matches.Select(m => m.ItemId).SequenceEqual(new[] { "m3", "m2", "m1" }),
            $"B-4 rapid typing delivers only latest debounced query (got {deliveredTyping.Count})");
    }

    // (b) Rapid streaming passive refreshes coalesce and deliver latest revision without jumping.
    var deliveredPassive = new List<ChatFindSearchResult>();
    var passiveDone = new TaskCompletionSource<ChatFindSearchResult>(TaskCreationOptions.RunContinuationsAsynchronously);
    void OnPassive(ChatFindSearchResult r)
    {
        lock (deliveredPassive) { deliveredPassive.Add(r); }
        if (r.Revision == 6) passiveDone.TrySetResult(r);
    }
    for (long rev = 3; rev <= 6; rev++)
    {
        _ = findCtrl.ScheduleSearchAsync("h1/s1", rev, snap2, "alpha", false, navigateToFirst: false, immediate: false, passiveCoalesced: true, OnPassive);
    }
    var passiveCompleted = await Task.WhenAny(passiveDone.Task, Task.Delay(3000));
    Check(passiveCompleted == passiveDone.Task, "B-4 coalesced passive streaming refresh completes");
    await Task.Delay(60);
    lock (deliveredPassive)
    {
        Check(deliveredPassive.Count == 1 && deliveredPassive[0].Revision == 6 && !deliveredPassive[0].NavigateToFirst,
            $"B-4 passive streaming refreshes coalesce to latest revision without jumping (got {deliveredPassive.Count})");
    }

    // (c) Context switch cancels in-flight search cleanly (never delivers stale session results).
    int staleAfterSwitch = 0;
    _ = findCtrl.ScheduleSearchAsync("h1/s1", 6, snap2, "alpha", false, navigateToFirst: true, immediate: false, passiveCoalesced: false, _ => Interlocked.Increment(ref staleAfterSwitch));
    findCtrl.ResetContext("h2/s2");
    await Task.Delay(80);
    Check(Volatile.Read(ref staleAfterSwitch) == 0, "B-4 ResetContext discards in-flight search cleanly");

    // (d) Direct CancellationToken cancels ChatFindEngine.Search.
    using var cancelledCts = new CancellationTokenSource();
    cancelledCts.Cancel();
    bool threwCancel = false;
    try { ChatFindEngine.Search(snap2, "alpha", false, cancelledCts.Token); }
    catch (OperationCanceledException) { threwCancel = true; }
    Check(threwCancel, "B-4 ChatFindEngine.Search honors CancellationToken");
}

// B-7 (§4.4 / §8): TurnPreviewStateMachine behavioral tests (120ms open, 200ms close, mid-fade re-entry, instant switch, ReducedMotion)
{
    var sm = new TurnPreviewStateMachine();

    // (a) Leave before 120ms open timer elapses -> never opens even if stale open tick fires.
    var enterT1 = sm.OnTickEnter("t1", reducedMotion: false);
    Check(enterT1.OpenTimer == PreviewTimerDirective.Start && enterT1.Visual == PreviewVisualAction.None && !sm.IsOpen && sm.OpenTimerArmed,
        "B-7 hover tick arms 120ms open delay without opening immediately");
    var leaveBeforeOpen = sm.OnRailLeave();
    Check(leaveBeforeOpen.OpenTimer == PreviewTimerDirective.Stop && !sm.OpenTimerArmed && !sm.IsOpen,
        "B-7 leaving before 120ms stops open timer");
    var staleOpen = sm.OnOpenTimerElapsed(reducedMotion: false);
    Check(staleOpen.Visual == PreviewVisualAction.None && !sm.IsOpen,
        "B-7 stale open timer firing after leave does not open preview");

    // (b) Hover tick + 120ms timer -> opens with entry horizontal slide (and no vertical Y slide).
    sm.OnTickEnter("t1", reducedMotion: false);
    var opened = sm.OnOpenTimerElapsed(reducedMotion: false);
    Check(opened.Visual == PreviewVisualAction.ShowInitial && opened.TargetStopId == "t1"
        && opened.UseEntryHorizontalSlide && !opened.UseVerticalYSlide && sm.IsOpen && sm.PreviewStopId == "t1",
        "B-7 open timer opens preview with entry horizontal slide only");

    // (c) Hover adjacent tick while open -> instant switch with no open delay, vertical Y slide only (no X slide).
    var switched = sm.OnTickEnter("t2", reducedMotion: false);
    Check(switched.Visual == PreviewVisualAction.SwitchTick && switched.TargetStopId == "t2"
        && switched.OpenTimer == PreviewTimerDirective.Stop && !switched.UseEntryHorizontalSlide && switched.UseVerticalYSlide
        && sm.PreviewStopId == "t2",
        "B-7 moving to adjacent tick while open switches immediately with vertical slide and no X slide");

    // (d) Leave rail arms 200ms close timer; entering card within 200ms cancels close cleanly.
    var leaveRail = sm.OnRailLeave();
    Check(leaveRail.CloseTimer == PreviewTimerDirective.Start && sm.CloseTimerArmed && sm.IsOpen,
        "B-7 leaving rail while open arms 200ms close timer");
    var enterCard = sm.OnCardEnter();
    Check(enterCard.CloseTimer == PreviewTimerDirective.Stop && !sm.CloseTimerArmed && sm.IsOpen,
        "B-7 moving onto preview card within 200ms cancels close");
    var ignoredClose = sm.OnCloseTimerElapsed();
    Check(ignoredClose.Visual == PreviewVisualAction.None && sm.IsOpen,
        "B-7 stale close timer while card hovered keeps preview open");

    // (e) Leave card >200ms starts fade-out; re-entering rail mid-fade cancels fade without closing.
    var leaveCard = sm.OnCardLeave();
    Check(leaveCard.CloseTimer == PreviewTimerDirective.Start && sm.CloseTimerArmed, "B-7 leaving card arms 200ms close timer");
    var startFade = sm.OnCloseTimerElapsed();
    Check(startFade.Visual == PreviewVisualAction.StartFadeOut && sm.IsFadingOut && sm.IsOpen && sm.PreviewStopId == "t2",
        "B-7 close timer elapsed after leaving starts fade-out while preserving PreviewStopId");
    var reentryRail = sm.OnRailEnter();
    Check(reentryRail.Visual == PreviewVisualAction.CancelFade && !sm.IsFadingOut && sm.IsOpen && sm.PreviewStopId == "t2",
        "B-7 re-entering rail mid-fade cancels fade and keeps preview open");
    Check(!sm.OnFadeOutCompleted() && sm.IsOpen, "B-7 stale fade completion callback after mid-fade re-entry is ignored");

    // (f) Leaving again and letting fade complete closes cleanly.
    sm.OnRailLeave();
    var fadeAgain = sm.OnCloseTimerElapsed();
    Check(fadeAgain.Visual == PreviewVisualAction.StartFadeOut && sm.IsFadingOut, "B-7 second leave starts fade-out");
    Check(sm.OnFadeOutCompleted() && !sm.IsOpen && !sm.IsFadingOut && sm.PreviewStopId is null,
        "B-7 fade completion transitions to closed cleanly");

    // (g) ReducedMotion disables BOTH entry X displacement and tick-to-tick Y displacement.
    sm.OnTickEnter("t1", reducedMotion: true);
    var rmOpen = sm.OnOpenTimerElapsed(reducedMotion: true);
    Check(rmOpen.Visual == PreviewVisualAction.ShowInitial && !rmOpen.UseEntryHorizontalSlide && !rmOpen.UseVerticalYSlide,
        "B-7 ReducedMotion disables entry horizontal slide");
    var rmSwitch = sm.OnTickEnter("t2", reducedMotion: true);
    Check(rmSwitch.Visual == PreviewVisualAction.SwitchTick && !rmSwitch.UseEntryHorizontalSlide && !rmSwitch.UseVerticalYSlide,
        "B-7 ReducedMotion disables tick-to-tick vertical slide");
    var dismissed = sm.DismissImmediate();
    Check(dismissed.Visual == PreviewVisualAction.HideImmediate && !sm.IsOpen && sm.PreviewStopId is null,
        "B-7 DismissImmediate resets preview state");
}

// B-8 (§4.1.4): Async Find concurrency — newer user navigation invalidates load-older/prepend jump,
// and passive tail streaming while background prepend search runs never cancels or drops the explicit jump.
{
    var b8Tracker = new FindLoadOlderTracker();
    using var b8Ctrl = new ChatFindController(inputDebounceMs: 25, passiveCoalesceMs: 25);

    // Ordering 1a: While "load older and continue" RPC is in flight, Next/Prev match or JumpToTurn/ScrollToLatest
    // calls RecordUserNavigation() -> returning older head-prepend MUST NOT hijack the user's newer navigation.
    long navBefore = b8Tracker.UserNavigationGeneration;
    long req1 = b8Tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 20);
    b8Tracker.OnRpcCompleted(req1, historyLoading: true, historyFailed: false, snapshotConversationRevision: 20);
    Check(b8Tracker.IsPending, "B-8 intent armed while load_older_history RPC is in flight");
    long navAfterClick = b8Tracker.RecordUserNavigation();
    Check(navAfterClick == navBefore + 1 && !b8Tracker.IsPending && b8Tracker.PendingPrependJump is null,
        "B-8 RecordUserNavigation increments generation and clears in-flight load-older intent");
    var latePrepend = b8Tracker.OnConversationDelta("h1/s1", newConversationRevision: 21, wasReset: false, new HashSet<string> { "old-1" }, historyStillLoading: false);
    Check(!latePrepend.Consumed && latePrepend.PendingPrependJump is null && b8Tracker.PendingPrependJump is null,
        "B-8 late older page arriving after Next/JumpToTurn never produces a jump");

    // Ordering 1b: Head-prepend already arrived and background prepend search is running; user clicks Next/JumpToTurn
    // before background search delivers -> TryConsumePendingPrependJump rejects the stale jump.
    var b8Mirror = new ConversationMirror();
    using (var d1 = JsonDocument.Parse("""{"context":"h1/s1","revision":1,"reset":true,"edits":[{"at":0,"remove":0,"items":[{"id":"m1","role":"User","blocks":[{"Text":{"text":"current alpha"}}]}]}]}"""))
        b8Mirror.Apply(d1.RootElement);
    long req2 = b8Tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 1);
    b8Tracker.OnRpcCompleted(req2, historyLoading: true, historyFailed: false, snapshotConversationRevision: 1);
    using (var d2 = JsonDocument.Parse("""{"context":"h1/s1","revision":2,"reset":false,"edits":[{"at":0,"remove":0,"items":[{"id":"old-alpha","role":"User","blocks":[{"Text":{"text":"older alpha match"}}]},{"id":"old-other","role":"Assistant","blocks":[{"Text":{"text":"no hit"}}]}]}]}"""))
        b8Mirror.Apply(d2.RootElement);
    var prepOutcome1b = b8Tracker.OnConversationDelta("h1/s1", 2, wasReset: false, b8Mirror.LastPrependedItemIds, historyStillLoading: false);
    Check(prepOutcome1b.PendingPrependJump is not null, "B-8 head prepend arms PendingPrependJump");

    var result1bTcs = new TaskCompletionSource<ChatFindSearchResult>(TaskCreationOptions.RunContinuationsAsynchronously);
    _ = b8Ctrl.ScheduleSearchAsync(
        "h1/s1",
        2,
        b8Mirror.ImmutableSnapshot,
        "alpha",
        includeTools: false,
        navigateToFirst: false,
        immediate: true,
        passiveCoalesced: false,
        r => result1bTcs.TrySetResult(r),
        userNavigationGeneration: b8Tracker.UserNavigationGeneration,
        pendingPrependJump: prepOutcome1b.PendingPrependJump,
        overrideDelayMs: 35);
    // User clicks JumpToTurn while background prepend search is still in flight:
    b8Tracker.RecordUserNavigation();
    var r1bWait = await Task.WhenAny(result1bTcs.Task, Task.Delay(3000));
    Check(r1bWait == result1bTcs.Task, "B-8 background search completes");
    var r1b = await result1bTcs.Task;
    Check(!b8Tracker.TryConsumePendingPrependJump(r1b.PendingPrependJump!.RequestGeneration, "h1/s1", "alpha", currentIncludeTools: false),
        "B-8 stale background prepend jump rejected after newer user navigation");

    // Ordering 1c: Debounced typing search (navigateToFirst=true) arriving after JumpToTurn carries stale UserNavigationGeneration.
    long navAtType = b8Tracker.UserNavigationGeneration;
    var typeTcs = new TaskCompletionSource<ChatFindSearchResult>(TaskCreationOptions.RunContinuationsAsynchronously);
    _ = b8Ctrl.ScheduleSearchAsync(
        "h1/s1",
        2,
        b8Mirror.ImmutableSnapshot,
        "alpha",
        includeTools: false,
        navigateToFirst: true,
        immediate: false,
        passiveCoalesced: false,
        r => typeTcs.TrySetResult(r),
        userNavigationGeneration: navAtType);
    b8Tracker.RecordUserNavigation();
    var typeWait = await Task.WhenAny(typeTcs.Task, Task.Delay(3000));
    Check(typeWait == typeTcs.Task, "B-8 debounced typing search completes");
    var typeRes = await typeTcs.Task;
    Check(typeRes.UserNavigationGeneration != b8Tracker.UserNavigationGeneration,
        "B-8 debounced search reports pre-navigation generation so UI will not override newer JumpToTurn");

    // Ordering 2: Head-prepend arrives -> background prepend search starts -> passive tail streaming updates arrive
    // BEFORE prepend search finishes -> prepend search is NOT cancelled, delivers explicit jump ONCE, and
    // coalesced deferred passive refresh runs afterward without re-jumping!
    long req3 = b8Tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 2);
    b8Tracker.OnRpcCompleted(req3, historyLoading: true, historyFailed: false, snapshotConversationRevision: 2);
    using (var d3 = JsonDocument.Parse("""{"context":"h1/s1","revision":3,"reset":false,"edits":[{"at":0,"remove":0,"items":[{"id":"older-2-alpha","role":"User","blocks":[{"Text":{"text":"deep history alpha"}}]}]}]}"""))
        b8Mirror.Apply(d3.RootElement);
    var prepOutcome2 = b8Tracker.OnConversationDelta("h1/s1", 3, wasReset: false, b8Mirror.LastPrependedItemIds, historyStillLoading: false);
    Check(prepOutcome2.PendingPrependJump is not null, "B-8 Ordering 2 arms PendingPrependJump");

    var orderedResults = new List<ChatFindSearchResult>();
    var twoResultsDone = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
    void RecordOrdered(ChatFindSearchResult r)
    {
        lock (orderedResults)
        {
            orderedResults.Add(r);
            if (orderedResults.Count >= 2) twoResultsDone.TrySetResult(true);
        }
    }

    // Hold background prepend search in flight for 45ms while tail streaming arrives.
    _ = b8Ctrl.ScheduleSearchAsync(
        "h1/s1",
        3,
        b8Mirror.ImmutableSnapshot,
        "alpha",
        includeTools: false,
        navigateToFirst: false,
        immediate: true,
        passiveCoalesced: false,
        RecordOrdered,
        userNavigationGeneration: b8Tracker.UserNavigationGeneration,
        pendingPrependJump: prepOutcome2.PendingPrependJump,
        overrideDelayMs: 45);

    // Passive tail stream #1 (rev 4) and #2 (rev 5) arrive BEFORE prepend search finishes!
    using (var d4 = JsonDocument.Parse("""{"context":"h1/s1","revision":4,"reset":false,"edits":[{"at":4,"remove":0,"items":[{"id":"tail-stream-1","role":"Assistant","blocks":[{"Text":{"text":"streaming token 1"}}]}]}]}"""))
        b8Mirror.Apply(d4.RootElement);
    var tailOutcome1 = b8Tracker.OnConversationDelta("h1/s1", 4, wasReset: false, b8Mirror.LastPrependedItemIds, historyStillLoading: false);
    Check(!tailOutcome1.Consumed && b8Tracker.PendingPrependJump is not null, "B-8 tail delta #1 preserves PendingPrependJump");
    _ = b8Ctrl.ScheduleSearchAsync("h1/s1", 4, b8Mirror.ImmutableSnapshot, "alpha", false, navigateToFirst: false, immediate: false, passiveCoalesced: true, RecordOrdered, userNavigationGeneration: b8Tracker.UserNavigationGeneration);

    using (var d5 = JsonDocument.Parse("""{"context":"h1/s1","revision":5,"reset":false,"edits":[{"at":5,"remove":0,"items":[{"id":"tail-stream-alpha","role":"Assistant","blocks":[{"Text":{"text":"streaming tail alpha"}}]}]}]}"""))
        b8Mirror.Apply(d5.RootElement);
    var tailOutcome2 = b8Tracker.OnConversationDelta("h1/s1", 5, wasReset: false, b8Mirror.LastPrependedItemIds, historyStillLoading: false);
    Check(!tailOutcome2.Consumed && b8Tracker.PendingPrependJump is not null, "B-8 tail delta #2 preserves PendingPrependJump");
    _ = b8Ctrl.ScheduleSearchAsync("h1/s1", 5, b8Mirror.ImmutableSnapshot, "alpha", false, navigateToFirst: false, immediate: false, passiveCoalesced: true, RecordOrdered, userNavigationGeneration: b8Tracker.UserNavigationGeneration);

    var bothDone = await Task.WhenAny(twoResultsDone.Task, Task.Delay(4000));
    Check(bothDone == twoResultsDone.Task, "B-8 Ordering 2 delivers prepend search followed by coalesced deferred passive refresh");
    await Task.Delay(60);

    lock (orderedResults)
    {
        Check(orderedResults.Count == 2, $"B-8 Ordering 2 expected exactly 2 results (prepend + coalesced rev 5), got {orderedResults.Count}");
        var first = orderedResults[0];
        var second = orderedResults[1];
        Check(first.Revision == 3 && first.PendingPrependJump?.RequestGeneration == req3 && first.PrependedMatch?.ItemId == "older-2-alpha",
            "B-8 Ordering 2 first result is the uncancelled prepend jump targeting strictly the prepended item (never the tail item)");
        Check(b8Tracker.TryConsumePendingPrependJump(first.PendingPrependJump!.RequestGeneration, "h1/s1", "alpha", currentIncludeTools: false),
            "B-8 Ordering 2 consumes one-shot PendingPrependJump on first result");
        Check(!b8Tracker.TryConsumePendingPrependJump(first.PendingPrependJump!.RequestGeneration, "h1/s1", "alpha", currentIncludeTools: false),
            "B-8 Ordering 2 rejects duplicate consumption");
        Check(second.Revision == 5 && second.PendingPrependJump is null && !second.NavigateToFirst && second.Matches.Any(m => m.ItemId == "tail-stream-alpha") && second.Matches.Any(m => m.ItemId == "older-2-alpha"),
            "B-8 Ordering 2 second result is the coalesced passive refresh at latest tail revision without jumping");
    }

    // Ordering 3: Conversation reset clears an unconsumed PendingPrependJump.
    long req4 = b8Tracker.Begin("h1/s1", "alpha", includeTools: false, startConversationRevision: 5);
    b8Tracker.OnRpcCompleted(req4, historyLoading: true, historyFailed: false, snapshotConversationRevision: 5);
    b8Tracker.OnConversationDelta("h1/s1", 6, wasReset: false, new HashSet<string> { "p1" }, historyStillLoading: false);
    Check(b8Tracker.PendingPrependJump is not null, "B-8 PendingPrependJump armed before reset");
    b8Tracker.OnConversationDelta("h1/s1", 7, wasReset: true, new HashSet<string>(), historyStillLoading: false);
    Check(b8Tracker.PendingPrependJump is null, "B-8 conversation reset clears unconsumed PendingPrependJump");

    // Ordering 4 (Round 3 race): Query B submitted synchronously INSIDE query A's prepend completion callback
    // MUST NOT be cancelled or starved by query A's stale deferred passive refresh!
    {
        var raceMirror = new ConversationMirror();
        using (var d1 = JsonDocument.Parse("""{"context":"h1/s1","revision":1,"reset":true,"edits":[{"at":0,"remove":0,"items":[{"id":"beta-hit","role":"Assistant","blocks":[{"Text":{"text":"beta target match"}}]}]}]}"""))
            raceMirror.Apply(d1.RootElement);
        using (var d2 = JsonDocument.Parse("""{"context":"h1/s1","revision":2,"reset":false,"edits":[{"at":0,"remove":0,"items":[{"id":"alpha-old","role":"User","blocks":[{"Text":{"text":"alpha older match"}}]}]}]}"""))
            raceMirror.Apply(d2.RootElement);
        var snapAtPrepend = raceMirror.ImmutableSnapshot;
        using (var d3 = JsonDocument.Parse("""{"context":"h1/s1","revision":3,"reset":false,"edits":[{"at":2,"remove":0,"items":[{"id":"alpha-tail","role":"Assistant","blocks":[{"Text":{"text":"alpha tail stream"}}]}]}]}"""))
            raceMirror.Apply(d3.RootElement);
        var snapAtTail = raceMirror.ImmutableSnapshot;

        var jumpA = new FindPendingPrependJump(
            RequestGeneration: 99,
            Context: "h1/s1",
            Query: "alpha",
            IncludeTools: false,
            BoundUserNavigationGeneration: 1,
            PrependedItemIds: new HashSet<string> { "alpha-old" });

        var queryBResultTcs = new TaskCompletionSource<ChatFindSearchResult>(TaskCreationOptions.RunContinuationsAsynchronously);
        var deliveredInRace = new List<ChatFindSearchResult>();
        using var raceCtrl = new ChatFindController(inputDebounceMs: 25, passiveCoalesceMs: 20);

        _ = raceCtrl.ScheduleSearchAsync(
            "h1/s1",
            2,
            snapAtPrepend,
            "alpha",
            includeTools: false,
            navigateToFirst: false,
            immediate: true,
            passiveCoalesced: false,
            onCompleted: r =>
            {
                lock (deliveredInRace) { deliveredInRace.Add(r); }
                // Synchronously submit new query B ("beta") right inside query A's prepend completion callback!
                _ = raceCtrl.ScheduleSearchAsync(
                    "h1/s1",
                    3,
                    snapAtTail,
                    "beta",
                    includeTools: false,
                    navigateToFirst: true,
                    immediate: false,
                    passiveCoalesced: false,
                    onCompleted: rb =>
                    {
                        lock (deliveredInRace) { deliveredInRace.Add(rb); }
                        queryBResultTcs.TrySetResult(rb);
                    },
                    userNavigationGeneration: 2);
            },
            userNavigationGeneration: 1,
            pendingPrependJump: jumpA,
            overrideDelayMs: 40);

        // Queue deferred passive refresh for query A while query A's prepend search is in flight.
        _ = raceCtrl.ScheduleSearchAsync(
            "h1/s1",
            3,
            snapAtTail,
            "alpha",
            includeTools: false,
            navigateToFirst: false,
            immediate: false,
            passiveCoalesced: true,
            onCompleted: r => { lock (deliveredInRace) { deliveredInRace.Add(r); } },
            userNavigationGeneration: 1);

        var raceDone = await Task.WhenAny(queryBResultTcs.Task, Task.Delay(3000));
        Check(raceDone == queryBResultTcs.Task, "B-8 Ordering 4 query B submitted inside prepend callback completes (not cancelled by stale deferred query A)");
        await Task.Delay(80);
        lock (deliveredInRace)
        {
            Check(deliveredInRace.Count == 2, $"B-8 Ordering 4 expected exactly 2 deliveries (prepend A + query B; stale deferred A dropped), got {deliveredInRace.Count}");
            Check(deliveredInRace[0].Query == "alpha" && deliveredInRace[0].PrependedMatch?.ItemId == "alpha-old",
                "B-8 Ordering 4 first delivery is prepend A");
            Check(deliveredInRace[1].Query == "beta" && deliveredInRace[1].Matches.Select(m => m.ItemId).SequenceEqual(new[] { "beta-hit" })
                && deliveredInRace[1].Generation == raceCtrl.CurrentGeneration,
                "B-8 Ordering 4 second delivery is query B at latest generation with zero stale deferred A overwrite");
        }

        // Ordering 5: CancelPending() called synchronously inside prepend completion callback drops stale deferred passive refresh.
        int deferredAfterCancel = 0;
        var cancelCallbackRan = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        _ = raceCtrl.ScheduleSearchAsync(
            "h1/s1",
            2,
            snapAtPrepend,
            "alpha",
            includeTools: false,
            navigateToFirst: false,
            immediate: true,
            passiveCoalesced: false,
            onCompleted: _ =>
            {
                raceCtrl.CancelPending();
                cancelCallbackRan.TrySetResult(true);
            },
            userNavigationGeneration: 3,
            pendingPrependJump: jumpA,
            overrideDelayMs: 35);
        _ = raceCtrl.ScheduleSearchAsync(
            "h1/s1",
            3,
            snapAtTail,
            "alpha",
            includeTools: false,
            navigateToFirst: false,
            immediate: false,
            passiveCoalesced: true,
            onCompleted: _ => Interlocked.Increment(ref deferredAfterCancel),
            userNavigationGeneration: 3);
        Check(await Task.WhenAny(cancelCallbackRan.Task, Task.Delay(3000)) == cancelCallbackRan.Task, "B-8 Ordering 5 prepend callback ran");
        await Task.Delay(80);
        Check(Volatile.Read(ref deferredAfterCancel) == 0, "B-8 Ordering 5 CancelPending inside callback atomically drops stale deferred passive refresh");
    }
}

// Json.Raw() safety on Undefined elements + full validation of SelfTest --ui-acceptance synthetic fixtures
{
    JsonElement undef = default;
    Check(undef.Raw() == "", "Json.Raw() safely returns empty string on JsonValueKind.Undefined");
    using (var minimal = JsonDocument.Parse("{}"))
    {
        var root = minimal.RootElement;
        Check(root.Field("approval").Raw() == "" && root.Field("question").Raw() == ""
            && root.Field("pending_host_key").Raw() == "" && root.Field("failure").Raw() == ""
            && root.Field("models").Raw() == "" && root.Field("pending_actions").Raw() == "",
            "Json.Raw() safely handles missing snapshot fields without throwing");
    }

    long nowMs = 1700000000000;
    using var snapDoc = JsonDocument.Parse(SelfTest.BuildAcceptanceSnapshotJson(nowMs));
    using var deltaDoc = JsonDocument.Parse(SelfTest.BuildAcceptanceConversationDeltaJson());
    var notices = SelfTest.BuildAcceptanceNotices(nowMs);
    var snap = snapDoc.RootElement;

    // Exercise every .Raw() signature field accessed by MainWindow.RenderState / RenderSessions / RenderComposer / RenderInteractions.
    Check(snap.Flag("initialized"), "acceptance snapshot initialized");
    Check(snap.Field("approval").Raw() == "null" && snap.Field("question").Raw() == "null"
        && snap.Field("pending_host_key").Raw() == "null" && snap.Field("failure").Raw() == "null",
        "acceptance snapshot explicitly serializes CoreSnapshot nullable fields");
    Check(snap.Field("workspace_session_order").Raw().Length > 2 && snap.Field("hosts").Raw().Length > 2
        && snap.Field("composer").Field("models").Raw().Length > 2 && snap.Field("pending_actions").Raw().Length > 2,
        "acceptance snapshot populates session order, hosts, models & pending actions");
    Check(snap.Array("hosts").Select(Host.From).Count() == 3 && snap.Array("hosts").Select(Host.From).All(h => h.sunshine_port == 47990),
        "acceptance hosts parse cleanly via Host.From (connected, long .local, and offline hosts)");

    var inbox = InboxSnapshotSummary.FromSnapshot(snap);
    var accUnread = InboxProjection.CountUnreadBySession(notices);
    int actualMultiUnread = notices.Count(n => !n.Read);
    Check(inbox.PendingActionCount == 1 && inbox.UnreadCount == actualMultiUnread
        && snap.Field("control_room").Number("unread_count") == actualMultiUnread
        && accUnread[("h-prod", "s-approval")] == 1
        && accUnread[("h-mac", "s-question")] == 12
        && accUnread[("h-prod", "s-failed")] == 105
        && accUnread[("h-offline", "s-done")] == 3,
        "acceptance fixture unread_count matches actual unread notices and covers 1 / 3 (offline) / 12 / 99+ (105)");

    var offlineConn = snap.Array("host_connections").First(hc => hc.Text("host_id") == "h-offline");
    var offlineSession = offlineConn.Array("sessions").First(s => s.Text("id") == "s-done");
    var offlineRow = SessionRowPresenter.Build(offlineSession, "h-offline", "gpu-box.ts.net", connected: false, selected: false, unreadCount: accUnread[("h-offline", "s-done")], nowMs: nowMs, showHostCue: true);
    Check(offlineRow.Status.DimIcon && offlineRow.Line2Text.StartsWith(Strings.StatusOffline, StringComparison.Ordinal)
        && offlineRow.HostCue == "gpu-box" && offlineRow.UnreadCount == 3,
        "acceptance offline row dims icon, prefixes 离线, keeps opaque unread badge, and strips .ts.net -> gpu-box");

    var activeSession = snap.Array("sessions").First(s => s.Text("id") == snap.Text("selected_session"));
    var activeRow = SessionRowPresenter.Build(activeSession, "h-prod", "wen-h255", connected: true, selected: true, unreadCount: accUnread.GetValueOrDefault(("h-prod", "s-active")), nowMs: nowMs);
    Check(activeRow.UnreadCount == 0 && activeRow.UnreadBadgeText is null, "§2.1 selected acceptance session never displays unread badge");
    var activeInfo = SessionInfoPresenter.Build(activeSession, "h-prod", "wen-h255", "Connected", "HerdrCore", "agent-active", activeRow.Status, id => id == "h-mac" ? "wen-mini" : "wen-h255");
    Check(activeInfo.Fields.Count >= 5, "acceptance Session Info popover has rich demoted metadata");

    using var singleSnapDoc = JsonDocument.Parse(SelfTest.BuildSingleHostAcceptanceSnapshotJson(nowMs));
    var singleNotices = SelfTest.BuildSingleHostAcceptanceNotices(nowMs);
    int actualSingleUnread = singleNotices.Count(n => !n.Read);
    Check(singleSnapDoc.RootElement.Number("unread_count") == actualSingleUnread
        && singleSnapDoc.RootElement.Field("control_room").Number("unread_count") == actualSingleUnread,
        "single-host acceptance snapshot unread_count matches actual single-host unread notices");
    Check(SessionHostFormatter.CountHostsWithNonArchivedSessions(singleSnapDoc.RootElement) == 1
        && !SessionHostFormatter.ShouldShowHostCue(singleSnapDoc.RootElement),
        "single-host acceptance fixture has 2nd host archived-only -> hides L2 host cues");

    var accMirror = new ConversationMirror();
    accMirror.Apply(deltaDoc.RootElement);
    Check(accMirror.Items.Count == 18 && ChatItemPresentation.Classify(accMirror.Items[0]).Kind == ChatItemRenderKind.GlobalInstructionsNotice,
        "acceptance conversation has 18 items starting with folded global AGENTS.md notice");
    var accTurns = ChatTurnIndex.Build(accMirror.Items);
    Check(accTurns.Count == 8 && accTurns.Any(t => t.Id == "t6"), "acceptance conversation indexes 8 user turns including t6");
    var accGeom = TurnRailGeometry.Compute(756, 650, accTurns.Count, previouslyVisible: false);
    Check(accGeom.RailVisible && accGeom.RailClearance >= TurnRailGeometry.RailGap, "acceptance rail geometry visible with >=12px clearance");
    var accMore = MoreMenuPlanner.BuildDesktopMenu(hasSession: true, hostConnected: true, isArchived: false, railVisible: accGeom.RailVisible, canPause: true, isPaused: false, supportsTerminal: true);
    Check(MoreMenuPlanner.CountCoreExecutableItems(accMore) == 6 && MoreMenuPlanner.CountCoreGroups(accMore) == 3,
        "acceptance More menu has 6 items across 3 groups");
    Check(SessionHostFormatter.ShouldShowHostCue(snap), "acceptance multi-host snapshot activates §2.2 host cue gate");
}

// §2.1, §2.2 & §8: Multi-host executing-machine cue gate, formatting, middle truncation, width cap, L1 unread dot & Muted contrast
{
    // (a) Multi-host gate: < 2 hosts (1 host, or 2nd host only has archived sessions) -> false; >= 2 -> true (invariant across filters/search/grouping)
    using (var singleHostDoc = JsonDocument.Parse("""
    {
      "host_connections": [
        { "host_id": "h1", "sessions": [{ "id": "s1", "archived": false }, { "id": "s2", "archived": false }] },
        { "host_id": "h2", "sessions": [] }
      ]
    }
    """))
    {
        Check(SessionHostFormatter.CountHostsWithNonArchivedSessions(singleHostDoc.RootElement) == 1
            && !SessionHostFormatter.ShouldShowHostCue(singleHostDoc.RootElement),
            "§2.2 single host with sessions (2nd host empty) hides host cue");
    }

    using (var secondArchivedOnlyDoc = JsonDocument.Parse("""
    {
      "host_connections": [
        { "host_id": "h1", "sessions": [{ "id": "s1", "archived": false }] },
        { "host_id": "h2", "sessions": [{ "id": "s2", "archived": true }] }
      ]
    }
    """))
    {
        Check(SessionHostFormatter.CountHostsWithNonArchivedSessions(secondArchivedOnlyDoc.RootElement) == 1
            && !SessionHostFormatter.ShouldShowHostCue(secondArchivedOnlyDoc.RootElement),
            "§2.2 second host having ONLY archived sessions still hides host cue");
    }

    using (var multiHostDoc = JsonDocument.Parse("""
    {
      "hosts": [
        { "id": "h1", "host": "100.68.139.34" },
        { "id": "h2", "host": "wenshiqideMac-mini.local" }
      ],
      "control_room": {
        "hosts": [
          { "host_id": "h1", "host_label": "wen-h255.ts.net" },
          { "host_id": "h2", "host_label": "wenshiqideMac-mini.local" }
        ]
      },
      "host_connections": [
        {
          "host_id": "h1",
          "connection": "Connected",
          "sessions": [
            { "id": "s1", "provider": "codex", "title": "Build API", "preview": "Running", "archived": false, "status": "working", "updated_ms": 1700000000000, "git_workspace": { "repo_name": "Kite", "repo_root": "/work/kite", "branch": "main", "linked": false, "write_locked": false } },
            { "id": "s-arch", "provider": "codex", "title": "Archived job", "preview": "Old", "archived": true, "status": "done", "updated_ms": 1700000000000 }
          ]
        },
        {
          "host_id": "h2",
          "connection": "Connected",
          "sessions": [
            { "id": "s2", "provider": "claude", "title": "Review docs", "preview": "Done", "archived": false, "status": "done", "updated_ms": 1700000000000 }
          ]
        }
      ]
    }
    """))
    {
        var snapRoot = multiHostDoc.RootElement;
        Check(SessionHostFormatter.CountHostsWithNonArchivedSessions(snapRoot) == 2
            && SessionHostFormatter.ShouldShowHostCue(snapRoot),
            "§2.2 >= 2 hosts with non-archived sessions activates host cue");

        // Exercise real filter, search, archived view, and project grouping transitions:
        // even when a view narrows visible rows to a single host, the workspace gate stays true and HostCue remains shown.
        var crLabels = SessionHostFormatter.ResolveControlRoomHostLabels(snapRoot);
        Check(crLabels["h1"] == "wen-h255.ts.net", "control_room.hosts[].host_label extracted for IP-configured host");
        bool gate = SessionHostFormatter.ShouldShowHostCue(snapRoot);
        var hostMap = snapRoot.Array("hosts").ToDictionary(h => h.Text("id"), h => h.Text("host"));
        var allBuilt = snapRoot.Array("host_connections")
            .SelectMany(hc => hc.Array("sessions").Select(s => (HostId: hc.Text("host_id"), Session: s, Row: SessionRowPresenter.Build(
                s,
                hc.Text("host_id"),
                hostMap[hc.Text("host_id")],
                connected: true,
                selected: false,
                unreadCount: 0,
                nowMs: 1700000180000,
                showHostCue: gate,
                controlRoomHostLabel: crLabels.GetValueOrDefault(hc.Text("host_id"))))))
            .ToList();

        // Filter Running narrows visible rows strictly to h1 (1 host) yet h1 keeps its control_room-resolved "wen-h255" cue!
        var runningOnly = allBuilt.Where(x => !x.Row.IsArchived && SessionRowPresenter.MatchesFilter(x.Row.Status, SessionListFilter.Running, x.Row.IsArchived)).ToList();
        Check(runningOnly.Count == 1 && runningOnly[0].HostId == "h1" && runningOnly[0].Row.HostCue == "wen-h255",
            "§2.2 Running filter narrows to 1 host (IP-configured h1) while keeping control_room-resolved HostCue 'wen-h255'");

        // Search narrows strictly to h2 ("Review docs") while keeping HostCue "wenshiqideMac-mini"
        var searchOnly = allBuilt.Where(x => !x.Row.IsArchived && x.Row.Title.Contains("Review", StringComparison.OrdinalIgnoreCase)).ToList();
        Check(searchOnly.Count == 1 && searchOnly[0].HostId == "h2" && searchOnly[0].Row.HostCue == "wenshiqideMac-mini",
            "§2.2 Search narrows to 1 host while keeping domain-stripped HostCue");

        // Archived view narrows strictly to h1 archived session while keeping HostCue "wen-h255"
        var archivedOnly = allBuilt.Where(x => x.Row.IsArchived).ToList();
        Check(archivedOnly.Count == 1 && archivedOnly[0].Row.HostCue == "wen-h255",
            "§2.2 Archived view keeps HostCue under workspace gate");

        // Project grouping splits into ["Kite", "其他"] and every grouped row keeps its HostCue
        var grouped = ProjectGrouping.Group(allBuilt.Where(x => !x.Row.IsArchived), Strings.ProjectGroupOther, x => GitWorkspaceSummary.From(x.Session.Field("git_workspace")));
        Check(grouped.Count == 2 && grouped.SelectMany(g => g.Items).All(x => !string.IsNullOrEmpty(x.Row.HostCue)),
            "§2.2 Project grouping preserves HostCue on every row");
    }

    // (b) Alias-first, control_room host_label resolution, domain-suffix stripping, and strict IP / port / user / SSH omission
    Check(SessionHostFormatter.FormatCue("Studio Mac", "100.68.139.34") == "Studio Mac", "§2.2 user alias takes priority even over IP");
    Check(SessionHostFormatter.FormatCue("Studio Box", "100.68.139.34") == "Studio Box", "§2.2 legitimate multi-word alias preserved");
    Check(SessionHostFormatter.FormatCue("Lab 192.168.1.42", "100.68.139.34") is null, "§2.2 multi-word alias containing IPv4 token rejected");
    Check(SessionHostFormatter.FormatCue("Lab (192.168.1.42)", "wen-h255.ts.net") == "wen-h255", "§2.2 parenthesized IPv4 alias falls back to safe hostname");
    // B-5: CJK/Unicode full-width punctuation & embedded IPv4/IPv6/port/SSH target checks
    Check(SessionHostFormatter.FormatCue("A （10.0.0.1）", "studio.local") == "studio", "B-5 full-width parenthesized IPv4 falls back to short hostname");
    Check(SessionHostFormatter.FormatCue("主机：192.168.1.2", "studio.local") == "studio", "B-5 CJK colon IPv4 falls back to short hostname");
    Check(SessionHostFormatter.FormatCue("主机：192.168.1.2", "192.168.1.2") is null, "B-5 CJK colon IPv4 omits cue when host is also IP");
    Check(SessionHostFormatter.FormatCue("节点（[fe80::1]）", "studio.local") == "studio", "B-5 CJK bracketed IPv6 falls back to short hostname");
    Check(SessionHostFormatter.FormatCue("foo（user@10.0.0.1）", "studio.local") == "studio", "B-5 CJK user@IPv4 falls back to short hostname");
    Check(SessionHostFormatter.FormatCue("foo（user＠10.0.0.1）", "studio.local") == "studio", "B-5 full-width @ target falls back to short hostname");
    Check(SessionHostFormatter.FormatCue("node（studio：22）", "studio.local") == "studio", "B-5 full-width host：port falls back to short hostname");
    Check(SessionHostFormatter.FormatCue("A（１０．０．０．１）", "studio.local") == "studio", "B-5 full-width digits IPv4 falls back to short hostname");
    Check(SessionHostFormatter.FormatCue("prod-10.0.0.1", "studio.local") == "studio", "B-5 hyphen-joined IPv4 falls back to short hostname");
    Check(SessionHostFormatter.FormatCue("Mac Studio 2", "100.68.139.34") == "Mac Studio 2", "B-5 valid multi-word alias with digit preserved");
    Check(SessionHostFormatter.FormatCue("主机（北京）", "100.68.139.34") == "主机（北京）", "B-5 valid CJK parenthesized alias preserved");
    Check(SessionHostFormatter.FormatCue("主机：北京", "100.68.139.34") == "主机：北京", "B-5 valid CJK colon alias without port/IP preserved");
    Check(SessionHostFormatter.ResolveHostCue("A （10.0.0.1）", "主机：192.168.1.2", "studio.local") == "studio", "B-5 ResolveHostCue rejects CJK-wrapped IPs across alias and control_room host_label");
    Check(InboxProjection.FormatHostLabel("A （10.0.0.1）", "主机：192.168.1.2", "studio.local", "foo（user@10.0.0.1）") == "studio", "B-5 Inbox FormatHostLabel shares full CJK IP/SSH sanitization");
    Check(InboxProjection.FormatHostLabel("节点（[fe80::1]）", null, "10.0.0.1", "foo（user@10.0.0.1）") is null, "B-5 Inbox FormatHostLabel omits when all inputs contain CJK-wrapped IPs/SSH");
    Check(SessionHostFormatter.FormatCue("Lab 192.168.1.42:2222", "100.68.139.34") is null, "§2.2 multi-word alias containing IPv4:port rejected");
    Check(SessionHostFormatter.ResolveHostCue("Lab 192.168.1.42", "Lab 100.68.139.34", "100.68.139.34") is null, "§2.2 multi-word IPv4 rejected across alias and control_room host_label");
    Check(SessionHostFormatter.ResolveHostCue(null, "wen-h255.ts.net", "100.68.139.34") == "wen-h255", "§2.2 control_room FQDN resolves for IP-configured host and strips domain");
    Check(SessionHostFormatter.ResolveHostCue(null, "Workstation GPU", "100.68.139.34") == "Workstation GPU", "§2.2 control_room alias with spaces preserved for IP-configured host");
    Check(SessionHostFormatter.ResolveHostCue(null, "100.68.139.34", "100.68.139.34") is null, "§2.2 control_room raw IP still omitted");
    Check(SessionHostFormatter.FormatCue("  ", "wenshiqideMac-mini.local") == "wenshiqideMac-mini", "§2.2 strips .local domain suffix");
    Check(SessionHostFormatter.FormatCue(null, "wen-h255.tailnet123.ts.net") == "wen-h255", "§2.2 strips multi-segment domain suffix");
    Check(SessionHostFormatter.FormatCue(null, "wen-mini") == "wen-mini", "§2.2 keeps plain hostname unchanged");
    Check(SessionHostFormatter.FormatCue(null, "100.68.139.34") is null, "§2.2 omits IPv4 address when no alias");
    Check(SessionHostFormatter.FormatCue(null, "127.0.0.1") is null, "§2.2 omits loopback IPv4");
    Check(SessionHostFormatter.FormatCue(null, "2001:db8::1") is null, "§2.2 omits IPv6 address");
    Check(SessionHostFormatter.FormatCue(null, "[::1]") is null, "§2.2 omits bracketed IPv6 address");
    Check(SessionHostFormatter.FormatCue(null, "wenshiqi@wen-mini:22") is null, "§2.2 omits user@host:port SSH target");
    Check(SessionHostFormatter.FormatCue(null, "wen-mini:2222") is null, "§2.2 omits host:port");
    Check(SessionHostFormatter.FormatCue(null, "192-168-1-5.local") == "192-168-1-5", "§2.2 hyphenated hostname is not falsely rejected as IP");

    // Inbox card compact host formatting parity (#137/#143/#157/#163): alias-first, control_room host_label, domain-stripped, IP/port/SSH omitted
    Check(InboxProjection.FormatHostLabel("Work Mini", "wen-mini.local", "100.68.139.34", "100.68.139.34") == "Work Mini", "Inbox host label prefers alias");
    Check(InboxProjection.FormatHostLabel("Studio Box", null, "100.68.139.34", null) == "Studio Box", "Inbox host label keeps legitimate multi-word alias");
    Check(InboxProjection.FormatHostLabel("Lab 192.168.1.42", "Lab 100.68.139.34", "100.68.139.34", "Lab 192.168.1.42") is null, "Inbox host label rejects multi-word IPv4 alias across all inputs");
    Check(InboxProjection.FormatHostLabel("Lab 192.168.1.42", "wen-h255.ts.net", "100.68.139.34", "Lab 192.168.1.42") == "wen-h255", "Inbox host label falls back from multi-word IPv4 alias to safe control_room host");
    Check(InboxProjection.FormatHostLabel(null, "wen-h255.ts.net", "100.68.139.34", "100.68.139.34") == "wen-h255", "Inbox host label uses control_room host_label for IP-configured host");
    Check(InboxProjection.FormatHostLabel(null, null, "wenshiqideMac-mini.local", "wenshiqideMac-mini.local") == "wenshiqideMac-mini", "Inbox host label strips .local suffix");
    Check(InboxProjection.FormatHostLabel(null, null, null, "wen-h255.tailnet.ts.net") == "wen-h255", "Inbox host label strips fallback domain suffix");
    Check(InboxProjection.FormatHostLabel(null, "100.68.139.34", "100.68.139.34", "100.68.139.34") is null, "Inbox host label omits IPv4");
    Check(InboxProjection.FormatHostLabel(null, null, "2001:db8::1", "wenshiqi@wen-mini:22") is null, "Inbox host label omits IPv6 and SSH targets");

    // (c) Width cap min(96, 0.3 * textColumn) and middle truncation preserving distinguishing suffix
    Check(Math.Abs(SessionRowPresentation.ComputeHostCueMaxWidth(400) - 96.0) < 1e-6, "§2.1 width cap saturates at 96 DIP");
    Check(Math.Abs(SessionRowPresentation.ComputeHostCueMaxWidth(182) - 54.6) < 1e-6, "§2.1 narrow Windows sidebar caps at 0.3 * column");
    Check(SessionRowPresentation.UnreadBadgeHeight == 16.0
        && SessionRowPresentation.UnreadBadgeMinWidth == 16.0
        && SessionRowPresentation.UnreadBadgeHorizontalPadding == 5.0
        && SessionRowPresentation.UnreadBadgeRingThickness == 2.0
        && SessionRowPresentation.UnreadBadgeMinTitleGap == 6.0
        && SessionRowPresentation.HostCueLeadingGap == 8.0,
        "§2.1 avatar unread badge spec constants (h16, min-w16, pad 5, ring 2, >=6 title gap) and >=8 host cue gap");

    // Monospace proxy measurement (6 DIP per char) to deterministically validate middle truncation & suffix retention
    double MonoMeasure(string s) => s.Length * 6.0;
    Check(SessionHostFormatter.MiddleTruncate("wen-mini", 60.0, MonoMeasure) == "wen-mini", "§2.2 fits within budget without truncation");
    string trunc1 = SessionHostFormatter.MiddleTruncate("wenshiqideMac-mini", 54.0, MonoMeasure);
    Check(trunc1.Contains('…') && trunc1.StartsWith("wen", StringComparison.Ordinal) && trunc1.EndsWith("mini", StringComparison.Ordinal) && MonoMeasure(trunc1) <= 54.0,
        $"§2.2 middle truncation keeps prefix & distinguishing suffix within budget: '{trunc1}'");
    string trunc2 = SessionHostFormatter.MiddleTruncate("production-worker-h255", 54.0, MonoMeasure);
    Check(trunc2.Contains('…') && trunc2.EndsWith("h255", StringComparison.Ordinal) && MonoMeasure(trunc2) <= 54.0,
        $"§2.2 middle truncation preserves trailing host ID 'h255': '{trunc2}'");

    // (d) Row presentation: gate off vs gate on + offline row still shows host cue + IP host omits cue on that row only
    using (var rowDoc = JsonDocument.Parse("""
    {"id":"s-off","provider":"codex","title":"Deploy check","preview":"Waiting for reconnect","status":"working","updated_ms":1700000000000}
    """))
    {
        var singleRow = SessionRowPresenter.Build(rowDoc.RootElement, "h1", "wen-h255.ts.net", connected: false, selected: false, unreadCount: 3, nowMs: 1700000180000, showHostCue: false);
        Check(singleRow.HostCue is null && singleRow.Line2Text.StartsWith(Strings.StatusOffline, StringComparison.Ordinal) && singleRow.UnreadCount == 3,
            "§2.2 single-host gate omits HostCue while offline row keeps unread badge count");

        var multiOfflineRow = SessionRowPresenter.Build(rowDoc.RootElement, "h1", "wen-h255.ts.net", connected: false, selected: true, unreadCount: 3, nowMs: 1700000180000, showHostCue: true);
        Check(multiOfflineRow.HostCue == "wen-h255"
            && multiOfflineRow.Line2Text == $"{Strings.StatusOffline} · Waiting for reconnect"
            && !multiOfflineRow.Line2Text.Contains("wen-h255", StringComparison.Ordinal)
            && multiOfflineRow.UnreadCount == 0,
            "§2.2 offline row keeps '离线 · preview' on L2 left, shows 'wen-h255' on L2 right, and selected row suppresses unread badge");

        var ipOnlyRow = SessionRowPresenter.Build(rowDoc.RootElement, "h2", "100.68.139.34", connected: true, selected: false, unreadCount: 0, nowMs: 1700000180000, showHostCue: true);
        Check(ipOnlyRow.HostCue is null && ipOnlyRow.Tooltip.Contains("100.68.139.34", StringComparison.Ordinal),
            "§2.2 IP-only host omits L2 HostCue while keeping full address in desktop tooltip");
    }

    // (e) §2.1 & §8 Avatar top-right inner blue pill geometry (1 / 9 / 12 / 99+ leftward growth),
    // real SessionReadCoordinator open-succeeds vs open-fails vs auto-switch acknowledgment, and failed row coexistence
    {
        double[] sampleInnerPillWidths = [16.0, 16.0, 22.0, 30.0]; // "1", "9", "12", "99+" inner pill widths
        double? anchoredPillRight = null;
        double prevPillLeft = double.MaxValue;
        double expectedAvatarTop = (SessionRowPresentation.DesktopRowHeight - SessionRowPresentation.DesktopHarnessIconSize) / 2.0;
        double expectedAvatarRight = SessionRowPresentation.DesktopHorizontalPadding + SessionRowPresentation.DesktopHarnessIconSize;
        foreach (double w in sampleInnerPillWidths)
        {
            var g = SessionRowPresentation.ComputeAvatarUnreadBadgeGeometry(w);
            Check(Math.Abs(g.PillTop - (expectedAvatarTop - 4.0)) < 1e-6, $"§8 inner blue pill top == avatar.Top - 4 (w={w})");
            Check(Math.Abs(g.PillRight - (expectedAvatarRight + 4.0)) < 1e-6, $"§8 inner blue pill right == avatar.Right + 4 (w={w})");
            Check(!g.ClipsRowPadding, $"§8 outer ring must not clip row padding (w={w}): ring=({g.RingLeft}, {g.RingTop})");
            Check(g.MeetsTitleGap, $"§8 inner blue pill must keep >= 6 DIP gap to title (w={w}): gap={g.GapToTitle}");
            if (anchoredPillRight is null) anchoredPillRight = g.PillRight;
            else Check(Math.Abs(g.PillRight - anchoredPillRight.Value) < 1e-6, $"§8 inner pill right stays pinned while growing leftward (w={w})");
            Check(g.PillLeft <= prevPillLeft + 1e-6, $"§8 wider pill grows strictly leftward (w={w})");
            prevPillLeft = g.PillLeft;
        }

        // Real SessionReadCoordinator behavioral tests: open-fails vs open-succeeds vs Core auto-switch after archive/delete
        var liveNotices = new List<InboxNotice>
        {
            new("n1", "h1", "wen-h255", "s-fail", "Build", "Failed", 300, Read: false, Alerted: true, "", "", ""),
            new("n2", "h1", "wen-h255", "s-fail", "Build", "Failed", 200, Read: false, Alerted: false, "", "", ""),
            new("n3", "h2", "wen-mini", "s-neighbor", "Done", "Completed", 100, Read: false, Alerted: false, "", "", ""),
        };
        var markReadCalls = new List<(string Host, string Session)>();
        Task FakeMarkRead(string h, string s)
        {
            markReadCalls.Add((h, s));
            for (int i = 0; i < liveNotices.Count; i++)
            {
                if (liveNotices[i].HostId == h && liveNotices[i].SessionId == s)
                    liveNotices[i] = liveNotices[i] with { Read = true };
            }
            return Task.CompletedTask;
        }

        var coordinator = new SessionReadCoordinator();

        // 1) Failed open_session MUST NOT clear unread notices!
        bool failedOpen = await coordinator.OpenAndAcknowledgeAsync("h1", "s-fail", (_, _) => Task.FromResult(false), FakeMarkRead);
        var countsAfterFail = InboxProjection.CountUnreadBySession(liveNotices);
        Check(!failedOpen && markReadCalls.Count == 0 && InboxProjection.CountUnreadForSession(countsAfterFail, "h1", "s-fail", isSelected: false) == 2,
            "§8 failed open_session must NOT acknowledge or clear unread notices");
        Check(InboxProjection.CountUnreadForSession(countsAfterFail, "h1", "s-fail", isSelected: true) == 0, "§8 selected session excluded from badge");
        Check(InboxProjection.CountAggregateOtherUnread(countsAfterFail, "h1", "s-fail") == 1, "§8 aggregate other unread excludes open session");

        // 2) Successful open_session acknowledges unread notices immediately!
        bool succeededOpen = await coordinator.OpenAndAcknowledgeAsync("h1", "s-fail", (_, _) => Task.FromResult(true), FakeMarkRead);
        var countsAfterSuccess = InboxProjection.CountUnreadBySession(liveNotices);
        Check(succeededOpen && markReadCalls.Count == 1 && markReadCalls[0] == ("h1", "s-fail")
            && InboxProjection.CountUnreadForSession(countsAfterSuccess, "h1", "s-fail", isSelected: false) == 0,
            "§8 successful open_session acknowledges unread notices and clears count to 0");

        // 3) Automatic selection change (e.g. Core auto-selects s-neighbor after archive/delete):
        //    while window is inactive -> NOT acknowledged; once window is active -> immediately acknowledged!
        bool ackInactive = await coordinator.ReconcileFocusedSessionAsync(windowActive: false, "h2", "s-neighbor", liveNotices, FakeMarkRead);
        Check(!ackInactive && markReadCalls.Count == 1 && InboxProjection.CountUnreadForSession(InboxProjection.CountUnreadBySession(liveNotices), "h2", "s-neighbor", isSelected: false) == 1,
            "§8 inactive window does not prematurely clear auto-selected neighbor unread");

        bool ackAutoSwitch = await coordinator.ReconcileFocusedSessionAsync(windowActive: true, "h2", "s-neighbor", liveNotices, FakeMarkRead);
        Check(ackAutoSwitch && markReadCalls.Count == 2 && markReadCalls[1] == ("h2", "s-neighbor")
            && InboxProjection.CountUnreadForSession(InboxProjection.CountUnreadBySession(liveNotices), "h2", "s-neighbor", isSelected: false) == 0,
            "§8 active window immediately acknowledges auto-selected neighbor session so badge does not reappear on leave");

        // 4) New unread notice arriving for the already-focused session while active is immediately acknowledged
        liveNotices.Add(new("n4", "h2", "wen-mini", "s-neighbor", "New reply", "Completed", 400, Read: false, Alerted: false, "", "", ""));
        bool ackIncoming = await coordinator.ReconcileFocusedSessionAsync(windowActive: true, "h2", "s-neighbor", liveNotices, FakeMarkRead);
        Check(ackIncoming && markReadCalls.Count == 3 && InboxProjection.CountUnreadForSession(InboxProjection.CountUnreadBySession(liveNotices), "h2", "s-neighbor", isSelected: false) == 0,
            "§8 incoming unread notice for currently visible active session is acknowledged immediately");

        // 5) WPF UI thread-affinity: SessionReadCoordinator must preserve the caller's SynchronizationContext
        //    across real async ThreadPool continuations so markReadAsync can safely invoke RenderSessions().
        using (var uiCtx = new SingleThreadSyncContext())
        {
            var syncCoord = new SessionReadCoordinator();
            bool openMarkReadRanOnUi = false;
            bool openMarkReadAfterAwaitOnUi = false;
            bool openCallerAfterOnUi = false;
            bool reconcileMarkReadRanOnUi = false;
            bool reconcileMarkReadAfterAwaitOnUi = false;
            bool reconcileCallerAfterOnUi = false;
            int openSessionThreadId = -1;

            await uiCtx.RunAsync(async () =>
            {
                Check(Environment.CurrentManagedThreadId == uiCtx.ThreadId && ReferenceEquals(SynchronizationContext.Current, uiCtx),
                    "test runner enters custom single-thread SynchronizationContext");

                bool opened = await syncCoord.OpenAndAcknowledgeAsync(
                    "h1",
                    "s-ui",
                    openSessionAsync: async (_, _) => await Task.Run(async () =>
                    {
                        await Task.Delay(10);
                        openSessionThreadId = Environment.CurrentManagedThreadId;
                        return true;
                    }),
                    markReadAsync: async (_, _) =>
                    {
                        openMarkReadRanOnUi = Environment.CurrentManagedThreadId == uiCtx.ThreadId
                            && ReferenceEquals(SynchronizationContext.Current, uiCtx);
                        await Task.Run(() => Task.Delay(10));
                        openMarkReadAfterAwaitOnUi = Environment.CurrentManagedThreadId == uiCtx.ThreadId
                            && ReferenceEquals(SynchronizationContext.Current, uiCtx);
                    });
                openCallerAfterOnUi = opened && Environment.CurrentManagedThreadId == uiCtx.ThreadId
                    && ReferenceEquals(SynchronizationContext.Current, uiCtx);

                var unreadList = new[] { new InboxNotice("n-ui", "h2", "wen-mini", "s-ui-2", "Done", "Completed", 500, Read: false, Alerted: false, "", "", "") };
                bool reconciled = await syncCoord.ReconcileFocusedSessionAsync(
                    windowActive: true,
                    "h2",
                    "s-ui-2",
                    unreadList,
                    markReadAsync: async (_, _) =>
                    {
                        reconcileMarkReadRanOnUi = Environment.CurrentManagedThreadId == uiCtx.ThreadId
                            && ReferenceEquals(SynchronizationContext.Current, uiCtx);
                        await Task.Run(() => Task.Delay(10));
                        reconcileMarkReadAfterAwaitOnUi = Environment.CurrentManagedThreadId == uiCtx.ThreadId
                            && ReferenceEquals(SynchronizationContext.Current, uiCtx);
                    });
                reconcileCallerAfterOnUi = reconciled && Environment.CurrentManagedThreadId == uiCtx.ThreadId
                    && ReferenceEquals(SynchronizationContext.Current, uiCtx);
            });

            Check(openSessionThreadId != -1 && openSessionThreadId != uiCtx.ThreadId, "openSessionAsync actually hopped to ThreadPool");
            Check(openMarkReadRanOnUi && openMarkReadAfterAwaitOnUi && openCallerAfterOnUi,
                "SessionReadCoordinator.OpenAndAcknowledgeAsync must resume markReadAsync on caller SynchronizationContext");
            Check(reconcileMarkReadRanOnUi && reconcileMarkReadAfterAwaitOnUi && reconcileCallerAfterOnUi,
                "SessionReadCoordinator.ReconcileFocusedSessionAsync must resume markReadAsync on caller SynchronizationContext");
        }

        // 6) Inbox rebuild signature reacts immediately when control_room.hosts[].host_label or host alias updates while Inbox is open
        {
            var sampleNotices = new[] { new InboxNotice("n-sig", "h1", "100.68.139.34", "s1", "Done", "Completed", 100, Read: true, Alerted: false, "", "", "") };
            using var beforeDoc = JsonDocument.Parse("""
            {
              "pending_action_count": 0, "unread_count": 0, "pending_actions": [],
              "hosts": [{ "id": "h1", "host": "100.68.139.34" }],
              "control_room": { "hosts": [{ "host_id": "h1", "host_label": "100.68.139.34", "latency_ms": 12 }] }
            }
            """);
            using var telemetryOnlyDoc = JsonDocument.Parse("""
            {
              "pending_action_count": 0, "unread_count": 0, "pending_actions": [],
              "hosts": [{ "id": "h1", "host": "100.68.139.34" }],
              "control_room": { "hosts": [{ "host_id": "h1", "host_label": "100.68.139.34", "latency_ms": 99 }] }
            }
            """);
            using var resolvedDoc = JsonDocument.Parse("""
            {
              "pending_action_count": 0, "unread_count": 0, "pending_actions": [],
              "hosts": [{ "id": "h1", "host": "100.68.139.34" }],
              "control_room": { "hosts": [{ "host_id": "h1", "host_label": "wen-h255.ts.net", "latency_ms": 99 }] }
            }
            """);
            using var aliasDoc = JsonDocument.Parse("""
            {
              "pending_action_count": 0, "unread_count": 0, "pending_actions": [],
              "hosts": [{ "id": "h1", "alias": "Studio Box", "host": "100.68.139.34" }],
              "control_room": { "hosts": [{ "host_id": "h1", "host_label": "wen-h255.ts.net", "latency_ms": 99 }] }
            }
            """);
            string sigBefore = InboxProjection.BuildWindowSignature(beforeDoc.RootElement, InboxSnapshotSummary.FromSnapshot(beforeDoc.RootElement), 1, sampleNotices);
            string sigTelemetry = InboxProjection.BuildWindowSignature(telemetryOnlyDoc.RootElement, InboxSnapshotSummary.FromSnapshot(telemetryOnlyDoc.RootElement), 1, sampleNotices);
            string sigResolved = InboxProjection.BuildWindowSignature(resolvedDoc.RootElement, InboxSnapshotSummary.FromSnapshot(resolvedDoc.RootElement), 1, sampleNotices);
            string sigAlias = InboxProjection.BuildWindowSignature(aliasDoc.RootElement, InboxSnapshotSummary.FromSnapshot(aliasDoc.RootElement), 1, sampleNotices);
            Check(sigBefore == sigTelemetry, "Inbox signature ignores unrelated host telemetry churn when resolved labels are unchanged");
            Check(sigBefore != sigResolved, "Inbox signature changes immediately when control_room.hosts[].host_label resolves");
            Check(sigResolved != sigAlias, "Inbox signature changes immediately when explicit host alias updates");
        }

        // Failed row shows BOTH red bottom-right error status dot AND blue top-right 99+ unread badge
        using var failedDoc = JsonDocument.Parse("""{"id":"s-fail","provider":"pi","title":"Build","preview":"Link failed","status":"failed","updated_ms":1700000000000}""");
        var failedRow = SessionRowPresenter.Build(failedDoc.RootElement, "h1", "wen-h255", connected: true, selected: false, unreadCount: 105, nowMs: 1700000060000, showHostCue: true);
        Check(failedRow.Status.ShowDot && failedRow.Status.Tone == SessionStatusTone.Error && failedRow.Status.Label == Strings.StatusFailed
            && failedRow.UnreadCount == 105 && failedRow.UnreadBadgeText == "99+",
            "§8 failed row carries BOTH Error bottom-right status dot and Link 99+ top-right unread badge");
    }

    // (f) WCAG 2.1 contrast ratio check: Muted (#A5B6CB) on Surface (#141F2F) and Selected (#203B5B) >= 4.5:1, and Background (#0C1420) on Link (#92C6FF) >= 4.5:1
    static double RelativeLuminance(byte r, byte g, byte b)
    {
        static double Lin(byte c)
        {
            double s = c / 255.0;
            return s <= 0.03928 ? s / 12.92 : Math.Pow((s + 0.055) / 1.055, 2.4);
        }
        return 0.2126 * Lin(r) + 0.7152 * Lin(g) + 0.0722 * Lin(b);
    }
    static double ContrastRatio((byte R, byte G, byte B) fg, (byte R, byte G, byte B) bg)
    {
        double l1 = RelativeLuminance(fg.R, fg.G, fg.B);
        double l2 = RelativeLuminance(bg.R, bg.G, bg.B);
        return (Math.Max(l1, l2) + 0.05) / (Math.Min(l1, l2) + 0.05);
    }
    double mutedOnSurface = ContrastRatio((0xA5, 0xB6, 0xCB), (0x14, 0x1F, 0x2F));
    double mutedOnSelected = ContrastRatio((0xA5, 0xB6, 0xCB), (0x20, 0x3B, 0x5B));
    double bgOnLink = ContrastRatio((0x0C, 0x14, 0x20), (0x92, 0xC6, 0xFF));
    Check(mutedOnSurface >= 4.5 && mutedOnSelected >= 4.5 && bgOnLink >= 4.5,
        $"§8 contrast must be >= 4.5:1 (Muted/Surface={mutedOnSurface:F2}:1, Muted/Selected={mutedOnSelected:F2}:1, Bg/Link={bgOnLink:F2}:1)");
}

// §5.8 & §8 (F1–F9): Chat viewport detached zero-perception accumulation, 24/48 hysteresis, and 64 ms smooth follow
{
    // F1: Directional hysteresis boundaries (23.99 / 24 / 24.01 / 48 / 48.01), 80 ms discrete idle timeout, unrealized tail guard
    {
        var ctrl = new ChatViewportFollowController();
        ctrl.ResetForSession("h1/s1");
        ctrl.OnUserUpwardInput(500.0, isDiscreteInput: true, nowMs: 100.0);
        Check(ctrl.Mode == ChatFollowMode.Detached && !ctrl.ReattachEligible, "F1 starts Detached after upward input");

        // Unrealized tail never marks reattach eligible even if numeric offset looks close.
        ctrl.OnUserDownwardInput(new ViewportMetrics(1000, 400, 595, TailRealized: false), isDiscreteInput: true, nowMs: 110.0);
        Check(!ctrl.ReattachEligible && !ctrl.OnUserGestureEnded(new ViewportMetrics(1000, 400, 595, TailRealized: false)) && ctrl.Mode == ChatFollowMode.Detached,
            "F1 unrealized tail never misclassified as bottom");

        // D = 24.01 -> NOT eligible
        var m2401 = new ViewportMetrics(1000, 400, 600 - 24.01, TailRealized: true);
        ctrl.OnUserDownwardInput(m2401, isDiscreteInput: true, nowMs: 200.0);
        Check(!ctrl.ReattachEligible, "F1 D=24.01 must NOT enable reattach");
        Check(!ctrl.TickDiscreteGestureTimeout(280.0, m2401) && ctrl.Mode == ChatFollowMode.Detached, "F1 D=24.01 stays Detached after 80 ms");

        // D = 24.00 -> eligible, waits full 80 ms discrete timeout before reattaching (79 ms still Detached, 80 ms Attached)
        var m2400 = new ViewportMetrics(1000, 400, 600 - 24.00, TailRealized: true);
        ctrl.OnUserDownwardInput(m2400, isDiscreteInput: true, nowMs: 300.0);
        Check(ctrl.ReattachEligible && ctrl.Mode == ChatFollowMode.Detached, "F1 D=24.00 marks eligible while gesture active");
        Check(!ctrl.TickDiscreteGestureTimeout(379.0, m2400) && ctrl.Mode == ChatFollowMode.Detached, "F1 79 ms before 80 ms timeout stays Detached");
        Check(ctrl.TickDiscreteGestureTimeout(380.0, m2400) && ctrl.Mode == ChatFollowMode.Attached, "F1 80 ms discrete idle timeout reattaches at D=24.00");

        // D = 23.99 -> eligible and reattaches on gesture end
        ctrl.OnUserUpwardInput(500.0);
        var m2399 = new ViewportMetrics(1000, 400, 600 - 23.99, TailRealized: true);
        ctrl.OnUserDownwardInput(m2399);
        Check(ctrl.ReattachEligible && ctrl.OnUserGestureEnded(m2399) && ctrl.Mode == ChatFollowMode.Attached, "F1 D=23.99 reattaches on gesture end");

        // Hysteresis band (24, 48]: after entering D <= 24, drifting to D = 48.00 preserves eligibility; D = 48.01 clears it.
        ctrl.OnUserUpwardInput(400.0);
        ctrl.OnUserDownwardInput(new ViewportMetrics(1000, 400, 580.0, TailRealized: true)); // D = 20 -> eligible
        Check(ctrl.ReattachEligible, "F1 entered D=20 eligible");
        var m4800 = new ViewportMetrics(1028, 400, 580.0, TailRealized: true); // D = 48.00
        ctrl.UpdateDirectionalHysteresis(m4800);
        Check(ctrl.ReattachEligible, "F1 D=48.00 preserves eligibility");
        var m4801 = new ViewportMetrics(1028.01, 400, 580.0, TailRealized: true); // D = 48.01
        ctrl.UpdateDirectionalHysteresis(m4801);
        Check(!ctrl.ReattachEligible && !ctrl.OnUserGestureEnded(m4801) && ctrl.Mode == ChatFollowMode.Detached, "F1 D=48.01 clears eligibility and stays Detached");

        // Verify passive growth D=20 -> D=55 -> D=35 clears stale eligibility immediately when exceeding 48!
        ctrl.OnUserDownwardInput(new ViewportMetrics(1000, 400, 580.0, TailRealized: true)); // D = 20 -> eligible
        Check(ctrl.ReattachEligible, "F1 passive-growth check armed at D=20");
        ctrl.OnPassiveLayoutOrClamp(new ViewportMetrics(1035, 400, 580.0, TailRealized: true)); // D = 55 > 48 -> clears!
        Check(!ctrl.ReattachEligible, "F1 passive growth to D=55 (>48) immediately clears eligibility");
        ctrl.OnPassiveLayoutOrClamp(new ViewportMetrics(1015, 400, 580.0, TailRealized: true)); // D = 35
        Check(!ctrl.ReattachEligible && !ctrl.OnUserGestureEnded(new ViewportMetrics(1015, 400, 580.0, TailRealized: true)) && ctrl.Mode == ChatFollowMode.Detached,
            "F1 D=20 -> passive D=55 -> D=35 does NOT leave stale eligibility armed");

        // Verify D = 48.00 actually reattaches on gesture end when still eligible
        ctrl.OnUserDownwardInput(new ViewportMetrics(1000, 400, 580.0, TailRealized: true));
        ctrl.UpdateDirectionalHysteresis(m4800);
        Check(ctrl.OnUserGestureEnded(m4800) && ctrl.Mode == ChatFollowMode.Attached, "F1 D=48.00 reattaches on gesture end");

        // Intra-gesture upward reversal: Detached -> enter D=20 -> reverse upward within SAME gesture to D=35 (<=48) stays eligible & reattaches on release;
        // reversing past 48 to D=48.01 clears eligibility & stays Detached on release!
        ctrl.OnUserUpwardInput(400.0);
        ctrl.OnUserGestureEnded(new ViewportMetrics(1000, 400, 400.0, TailRealized: true));
        ctrl.OnUserDownwardInput(new ViewportMetrics(1000, 400, 580.0, TailRealized: true)); // D=20 -> armed
        Check(ctrl.ReattachEligible && ctrl.UserGestureActive, "F1 intra-gesture armed at D=20");
        var rev35 = new ViewportMetrics(1000, 400, 565.0, TailRealized: true); // D=35 <= 48
        ctrl.OnUserScrollDelta(-15.0, rev35);
        Check(ctrl.ReattachEligible && ctrl.Mode == ChatFollowMode.Detached, "F1 intra-gesture reversal D=20->35 preserves ReattachEligible");
        Check(ctrl.OnUserGestureEnded(rev35) && ctrl.Mode == ChatFollowMode.Attached, "F1 intra-gesture D=20->35 reattaches cleanly on gesture end");

        ctrl.OnUserUpwardInput(400.0);
        ctrl.OnUserGestureEnded(new ViewportMetrics(1000, 400, 400.0, TailRealized: true));
        ctrl.OnUserDownwardInput(new ViewportMetrics(1000, 400, 580.0, TailRealized: true)); // D=20 -> armed
        var rev4801 = new ViewportMetrics(1000, 400, 600.0 - 48.01, TailRealized: true); // D=48.01 > 48
        ctrl.OnUserScrollDelta(-28.01, rev4801);
        Check(!ctrl.ReattachEligible && !ctrl.OnUserGestureEnded(rev4801) && ctrl.Mode == ChatFollowMode.Detached,
            "F1 intra-gesture reversal D=20->48.01 clears ReattachEligible and stays Detached");
    }

    // F2: Zero-threshold upward detach (0.1 DIP inside D <= 24 immediately detaches & cancels smooth follow; upward discrete closes cleanly after 80 ms)
    {
        var ctrl = new ChatViewportFollowController();
        ctrl.ResetForSession("h1/s1");
        long gen0 = ctrl.NavigationGeneration;
        var step = ctrl.StepAnimationFrame(16.67, new ViewportMetrics(1200, 400, 700, TailRealized: true), reducedMotion: false);
        Check(step.ShouldApplyOffset && ctrl.IsSmoothFollowing, "F2 smooth follow active");
        var mUp = new ViewportMetrics(1200, 400, 799.9, TailRealized: true); // D = 0.1!
        ctrl.OnUserScrollDelta(-0.1, mUp, isDiscreteInput: true, nowMs: 100.0);
        Check(ctrl.Mode == ChatFollowMode.Detached && !ctrl.IsAnimating && !ctrl.ReattachEligible && ctrl.NavigationGeneration == gen0 + 1 && ctrl.UserGestureActive,
            "F2 0.1-DIP upward input inside D<=24 immediately detaches and cancels smooth follow");
        Check(!ctrl.TickDiscreteGestureTimeout(180.0, mUp) && !ctrl.UserGestureActive && ctrl.Mode == ChatFollowMode.Detached,
            "F2 discrete upward gesture closes UserGestureActive cleanly after 80 ms without reattaching");
    }

    // F3: Transient non-scrollability while Detached never auto-reattaches; Attached growth > 48 stays Attached
    {
        var ctrl = new ChatViewportFollowController();
        ctrl.ResetForSession("h1/s1");
        ctrl.OnPassiveLayoutOrClamp(new ViewportMetrics(3000, 400, 500, TailRealized: true)); // Attached with +2100 growth
        Check(ctrl.Mode == ChatFollowMode.Attached, "F3 >48 single-step growth while Attached must NOT detach");

        ctrl.OnUserUpwardInput(300.0);
        // Shrink transiently so MaxOffset == 0 (non-scrollable)
        ctrl.OnPassiveLayoutOrClamp(new ViewportMetrics(250, 400, 0, TailRealized: true));
        Check(ctrl.Mode == ChatFollowMode.Detached && !ctrl.ShowScrollToLatestPill, "F3 transient non-scrollability keeps Detached and hides pill");
        // Grow again -> MUST remain Detached and show pill
        ctrl.OnPassiveLayoutOrClamp(new ViewportMetrics(1600, 400, 0, TailRealized: true));
        Check(ctrl.Mode == ChatFollowMode.Detached && ctrl.ShowScrollToLatestPill, "F3 renewed growth after non-scrollability stays Detached");
    }

    // F4: Detached zero-drift simulation (streaming, 100 new bubbles, tool updates, delayed height convergence, 10 head-prepends, keyboard & resize)
    //     Never overwrites offset with expected before asserting: below-viewport appends make ZERO scroll changes!
    {
        var ctrl = new ChatViewportFollowController();
        ctrl.ResetForSession("h1/s1");
        var rows = Enumerable.Range(0, 20).Select(i => (Id: $"r{i}", Height: 100.0)).ToList();
        double RowTop(string id)
        {
            double y = 0;
            foreach (var r in rows) { if (r.Id == id) return y; y += r.Height; }
            throw new InvalidOperationException("row missing");
        }
        double Extent() => rows.Sum(r => r.Height);

        double viewportH = 400.0;
        double offset = RowTop("r10") - (-12.5); // 1012.5
        ctrl.OnUserUpwardInput(offset);
        var anchor = new TranscriptScrollAnchor("h1/s1", "r10", RowTop("r10") - offset);
        ctrl.SetAnchor(anchor);

        // (a) 100 newly appended bubbles + 30 tail streaming chunks below viewport: ZERO scroll commands issued!
        double pinnedOffset = offset;
        for (int b = 0; b < 100; b++)
        {
            rows.Add(($"new-{b}", 64.0));
            ctrl.OnPassiveLayoutOrClamp(new ViewportMetrics(Extent(), viewportH, offset, TailRealized: false));
            double actualSignedY = RowTop(anchor.RowId) - offset;
            Check(Math.Abs(offset - pinnedOffset) < 1e-9 && Math.Abs(actualSignedY - anchor.SignedViewportY) < 1e-9 && ctrl.Mode == ChatFollowMode.Detached,
                $"F4 append-{b}: zero scroll command & 0.0 drift");
        }
        for (int s = 0; s < 30; s++)
        {
            rows[^1] = (rows[^1].Id, rows[^1].Height + 18.0);
            ctrl.OnPassiveLayoutOrClamp(new ViewportMetrics(Extent(), viewportH, offset, TailRealized: false));
            double actualSignedY = RowTop(anchor.RowId) - offset;
            Check(Math.Abs(offset - pinnedOffset) < 1e-9 && Math.Abs(actualSignedY - anchor.SignedViewportY) < 1e-9 && ctrl.Mode == ChatFollowMode.Detached,
                $"F4 stream-{s}: zero scroll command & 0.0 drift");
        }

        // (b) Above-anchor mutations shift RowTop(anchor) -> verify genuine non-zero offset restoration & 0.0 drift!
        void ApplyAboveAnchorCompensation(string phase)
        {
            double prevOffset = offset;
            double uncompensatedSignedY = RowTop(anchor.RowId) - offset;
            double expectedShift = uncompensatedSignedY - anchor.SignedViewportY;
            Check(Math.Abs(expectedShift) > 1.0, $"F4 {phase}: mutation actually shifted above-anchor extent");
            double maxOff = Math.Max(0, Extent() - viewportH);
            offset = ChatViewportFollowController.ComputeRestoredOffsetForAnchor(anchor, RowTop(anchor.RowId), maxOff);
            Check(Math.Abs((offset - prevOffset) - expectedShift) < 1e-9, $"F4 {phase}: restored offset compensated exact shift {expectedShift:F2}");
            double afterSignedY = RowTop(anchor.RowId) - offset;
            Check(Math.Abs(afterSignedY - anchor.SignedViewportY) < 1e-9 && ctrl.Mode == ChatFollowMode.Detached,
                $"F4 {phase}: 0.0 drift after pre-paint compensation");
        }

        rows[3] = (rows[3].Id, rows[3].Height + 240.0);
        ApplyAboveAnchorCompensation("tool-above-expand");
        rows[5] = (rows[5].Id, rows[5].Height - 32.0);
        ApplyAboveAnchorCompensation("delayed-height-converge");

        for (int p = 0; p < 10; p++)
        {
            rows.Insert(0, ($"pre-{p}", 85.0 + p * 7.0));
            ApplyAboveAnchorCompensation($"prepend-{p}");
        }

        // (c) Keyboard open & window resize (viewportH 400 -> 260 -> 520, rows reflow taller/shorter)
        var beforeKb = new ViewportMetrics(Extent(), viewportH, offset, TailRealized: false);
        viewportH = 260.0;
        for (int i = 0; i < 8; i++) rows[i] = (rows[i].Id, rows[i].Height + 14.0);
        offset = ctrl.ComputeOffsetForViewportResize(beforeKb, Extent() - viewportH, RowTop(anchor.RowId), reducedMotion: false);
        Check(Math.Abs((RowTop(anchor.RowId) - offset) - anchor.SignedViewportY) < 1e-9 && ctrl.Mode == ChatFollowMode.Detached,
            "F4 keyboard-resize preserves exact 0.0 drift");

        var beforeExpand = new ViewportMetrics(Extent(), viewportH, offset, TailRealized: false);
        viewportH = 520.0;
        offset = ctrl.ComputeOffsetForViewportResize(beforeExpand, Extent() - viewportH, RowTop(anchor.RowId), reducedMotion: false);
        Check(Math.Abs((RowTop(anchor.RowId) - offset) - anchor.SignedViewportY) < 1e-9 && ctrl.Mode == ChatFollowMode.Detached,
            "F4 window-expand preserves exact 0.0 drift");
    }

    // F5: 64 ms exponential curve monotonicity, zero overshoot, and 0.5 px arrival across 24 / 96 / 320 / 2000 DIP at 60/90/120 Hz
    foreach (double hz in new[] { 60.0, 90.0, 120.0 })
    {
        double dt = 1000.0 / hz;
        foreach (double growth in new[] { 24.0, 96.0, 320.0, 2000.0 })
        {
            var ctrl = new ChatViewportFollowController();
            ctrl.ResetForSession("h1/s1");
            double presented = 400.0;
            double target = presented + growth;
            double extent = target + 500.0;
            int frames = 0;
            while (frames < 1000)
            {
                var step = ctrl.StepAnimationFrame(dt, new ViewportMetrics(extent, 500.0, presented, TailRealized: true, DpiScale: 1.5), reducedMotion: false);
                Check(step.NextOffset >= presented - 1e-9 && step.NextOffset <= target + 1e-9,
                    $"F5 monotonic & zero overshoot (hz={hz}, growth={growth}, frame={frames})");
                if (step.ShouldApplyOffset)
                {
                    Check(step.NextOffset - presented <= ChatViewportFollowController.MaxSmoothErrorStep + 1e-6,
                        $"F5 per-frame step capped by min(e, 96)");
                    presented = step.NextOffset;
                }
                frames++;
                if (!step.KeepScheduling) break;
            }
            Check(Math.Abs(target - presented) <= ChatViewportFollowController.ArrivalToleranceDip(1.5) + 1e-9,
                $"F5 converged within 0.5 px (hz={hz}, growth={growth}, rem={target - presented:F4})");
            Check(!ctrl.IsSmoothFollowing && frames > 1, $"F5 smoothly animated over >1 frame and stopped cleanly (hz={hz}, growth={growth}, frames={frames})");
        }
    }

    // F6: Mid-animation upward cancel stops immediately at current displayed position with 0 recoil
    {
        var ctrl = new ChatViewportFollowController();
        ctrl.ResetForSession("h1/s1");
        var s1 = ctrl.StepAnimationFrame(16.67, new ViewportMetrics(2000, 500, 500, TailRealized: true), reducedMotion: false);
        Check(s1.ShouldApplyOffset && s1.NextOffset > 500 && s1.NextOffset < 1500 && ctrl.IsSmoothFollowing, "F6 mid-smooth-follow");
        ctrl.OnUserUpwardInput(s1.NextOffset);
        var s2 = ctrl.StepAnimationFrame(16.67, new ViewportMetrics(2000, 500, s1.NextOffset, TailRealized: true), reducedMotion: false);
        Check(!s2.ShouldApplyOffset && !s2.KeepScheduling && Math.Abs(s2.NextOffset - s1.NextOffset) < 1e-9 && ctrl.Mode == ChatFollowMode.Detached,
            "F6 mid-animation upward input cancels cleanly at exact displayed position");
    }

    // F7: Explicit return: <= min(320, V) uses 180 ms real wall-clock cubic ease-out (even across dropped frames); > min(320, V) or ReducedMotion uses atomic jump
    {
        var ctrl = new ChatViewportFollowController();
        ctrl.ResetForSession("h1/s1");
        ctrl.OnUserUpwardInput(800.0);

        // Short distance: D = 200 <= min(320, 500) -> 180 ms wall-clock cubic ease-out (90 ms dropped frame advances t=0.5, NOT stretched!)
        var shortDecision = ctrl.RequestExplicitReturnToLatest(new ViewportMetrics(1500, 500, 800, TailRealized: true), reducedMotion: false);
        Check(shortDecision.Accepted && !shortDecision.AtomicJump && shortDecision.StartAnimation && ctrl.IsExplicitReturning,
            "F7 short return starts 180 ms cubic ease-out animation");
        var mid = ctrl.StepAnimationFrame(90.0, new ViewportMetrics(1500, 500, 800.0, TailRealized: true), reducedMotion: false);
        double expectedPos = 800.0 + 200.0 * (1.0 - Math.Pow(1.0 - 0.5, 3.0));
        Check(Math.Abs(mid.NextOffset - expectedPos) < 1e-6, $"F7 90ms dropped frame uses wall-clock 180ms curve (got {mid.NextOffset:F4} vs {expectedPos:F4})");
        var end = ctrl.StepAnimationFrame(90.0, new ViewportMetrics(1500, 500, mid.NextOffset, TailRealized: true), reducedMotion: false);
        Check(end.ShouldApplyOffset && Math.Abs(end.NextOffset - 1000.0) < 1e-6 && !end.KeepScheduling && !ctrl.IsExplicitReturning,
            "F7 completes in exact 180 ms wall-clock time");

        // Large distance: D = 400 > min(320, 500) -> single atomic jump
        ctrl.OnUserUpwardInput(600.0);
        var longDecision = ctrl.RequestExplicitReturnToLatest(new ViewportMetrics(1500, 500, 600, TailRealized: true), reducedMotion: false);
        Check(longDecision.Accepted && longDecision.AtomicJump && !longDecision.StartAnimation && Math.Abs(longDecision.TargetOffset - 1000.0) < 1e-9,
            "F7 >min(320, V) executes single atomic jump");

        // ReducedMotion on short distance -> single atomic jump
        ctrl.OnUserUpwardInput(900.0);
        var rmDecision = ctrl.RequestExplicitReturnToLatest(new ViewportMetrics(1500, 500, 900, TailRealized: true), reducedMotion: true);
        Check(rmDecision.Accepted && rmDecision.AtomicJump && !rmDecision.StartAnimation, "F7 ReducedMotion executes atomic jump even for short distance");
    }

    // F8: Real async send lifecycle — failed/throwing send never reattaches; manual downward scroll / nav / session switch rejects delayed confirmation
    {
        var ctrl = new ChatViewportFollowController();
        ctrl.ResetForSession("h1/s1");
        ctrl.OnUserUpwardInput(300.0);
        var metricsAt300 = new ViewportMetrics(1200, 400, 300, TailRealized: true);

        // (a) Throwing send RPC -> rejected & stays Detached
        var failedThrow = await ctrl.ExecuteSendAndReturnOnConfirmAsync(
            () => Task.FromException<bool>(new IOException("network lost")),
            () => metricsAt300,
            () => false);
        Check(!failedThrow.Accepted && ctrl.Mode == ChatFollowMode.Detached, "F8 throwing send RPC stays Detached");

        // (b) False-returning send RPC -> rejected & stays Detached
        var failedFalse = await ctrl.ExecuteSendAndReturnOnConfirmAsync(
            () => Task.FromResult(false),
            () => metricsAt300,
            () => false);
        Check(!failedFalse.Accepted && ctrl.Mode == ChatFollowMode.Detached, "F8 unconfirmed send RPC stays Detached");

        // (c) User manually scrolls DOWNWARD to read while send is in flight -> NavigationGeneration bumped -> delayed confirm rejected!
        var downTcs = new TaskCompletionSource<bool>();
        var pendingDownSend = ctrl.ExecuteSendAndReturnOnConfirmAsync(() => downTcs.Task, () => new ViewportMetrics(1200, 400, 450, TailRealized: true), () => false);
        ctrl.OnUserDownwardInput(new ViewportMetrics(1200, 400, 450, TailRealized: true));
        downTcs.SetResult(true);
        var rejectedByDownwardNav = await pendingDownSend;
        Check(!rejectedByDownwardNav.Accepted && ctrl.Mode == ChatFollowMode.Detached,
            "F8 manual downward scroll while send in flight bumps NavigationGeneration and rejects delayed reattach");

        // (d) Session switch while send is in flight -> context mismatch -> rejected!
        var switchTcs = new TaskCompletionSource<bool>();
        var pendingSwitchSend = ctrl.ExecuteSendAndReturnOnConfirmAsync(() => switchTcs.Task, () => new ViewportMetrics(1200, 400, 100, TailRealized: true), () => false);
        ctrl.ResetForSession("h1/s2");
        ctrl.OnUserUpwardInput(100.0);
        switchTcs.SetResult(true);
        var rejectedBySessionSwitch = await pendingSwitchSend;
        Check(!rejectedBySessionSwitch.Accepted && ctrl.Mode == ChatFollowMode.Detached,
            "F8 session switch while send in flight rejects delayed reattach");

        // (e) Clean confirmed async send -> accepted & reattaches cleanly!
        var confirmedSend = await ctrl.ExecuteSendAndReturnOnConfirmAsync(
            () => Task.FromResult(true),
            () => new ViewportMetrics(1200, 400, 700, TailRealized: true),
            () => false);
        Check(confirmedSend.Accepted && ctrl.Mode == ChatFollowMode.Attached, "F8 clean confirmed async send reattaches");
    }

    // F9: Live ReducedMotion toggle mid-animation pins Attached immediately and leaves Detached anchor untouched
    {
        var ctrl = new ChatViewportFollowController();
        ctrl.ResetForSession("h1/s1");
        var mid = ctrl.StepAnimationFrame(16.67, new ViewportMetrics(1500, 500, 600, TailRealized: true), reducedMotion: false);
        Check(ctrl.IsSmoothFollowing && mid.NextOffset < 1000, "F9 Attached mid-animation before toggle");
        var pinned = ctrl.OnReducedMotionChanged(true, new ViewportMetrics(1500, 500, mid.NextOffset, TailRealized: true));
        Check(pinned.ShouldApplyOffset && Math.Abs(pinned.NextOffset - 1000.0) < 1e-9 && !pinned.KeepScheduling && !ctrl.IsAnimating,
            "F9 ReducedMotion ON pins Attached animation immediately");

        ctrl.OnUserUpwardInput(400.0);
        var det = ctrl.OnReducedMotionChanged(true, new ViewportMetrics(1500, 500, 400.0, TailRealized: true));
        Check(!det.ShouldApplyOffset && Math.Abs(det.NextOffset - 400.0) < 1e-9 && ctrl.Mode == ChatFollowMode.Detached,
            "F9 ReducedMotion ON leaves Detached anchor untouched");
    }
}

// §5.7 & §8 (S1–S6): Strict single-grapheme streaming reveal, Unicode cluster safety, lifecycle flush, and 6k-char incremental Markdown caching
{
    // S1: Active streaming delta strictly in {0, 1} on EVERY painted frame across 60 / 90 / 120 Hz and 240 / 500 / 1,000 grapheme bursts
    foreach (double hz in new[] { 60.0, 90.0, 120.0 })
    {
        double p = 1000.0 / hz;
        Check(Math.Abs(StrictSingleGraphemePacer.ComputeTargetIntervalMs(0, p) - Math.Max(24.0, p)) < 1e-6, $"S1 B=0 uses 24ms steady ({hz}Hz)");
        Check(Math.Abs(StrictSingleGraphemePacer.ComputeTargetIntervalMs(8, p) - Math.Max(24.0, p)) < 1e-6, $"S1 B=8 uses 24ms steady ({hz}Hz)");
        Check(Math.Abs(StrictSingleGraphemePacer.ComputeTargetIntervalMs(64, p) - p) < 1e-6, $"S1 B=64 reaches display period P ({hz}Hz)");

        foreach (int burstSize in new[] { 240, 500, 1000 })
        {
            var pacer = new StrictSingleGraphemePacer();
            string payload = new string('a', burstSize - 1) + "\n"; // LF terminator makes all burstSize safe
            pacer.Bind("m1", payload, streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: false);
            Check(pacer.RevealedGraphemes == 0, "S1 new active streaming item starts at 0");

            int prev = 0;
            int frames = 0;
            while (pacer.RevealedGraphemes < pacer.SafeGraphemes && frames < 5000)
            {
                var step = pacer.AdvanceFrame(p, p, preferReducedMotion: false, isVisible: true);
                int delta = pacer.RevealedGraphemes - prev;
                Check(delta is 0 or 1 && step.RevealedDelta == delta, $"S1 delta must be in {{0,1}} (hz={hz}, burst={burstSize}, frame={frames}, delta={delta})");
                prev = pacer.RevealedGraphemes;
                frames++;
            }
            Check(pacer.RevealedGraphemes == burstSize && frames >= burstSize, $"S1 revealed all {burstSize} graphemes strictly 1 at a time ({hz}Hz, frames={frames})");
        }
    }

    // S2: True sustained 150 graphemes/s incoming rate across real wall-clock time + severe dropped frames (120/250/500 ms) never burst >1 grapheme/frame
    {
        var pacer = new StrictSingleGraphemePacer();
        double p = 1000.0 / 60.0;
        var sb = new System.Text.StringBuilder();
        pacer.Bind("m-sustained", "", streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: false);
        double[] frameDts = [p, p, 120.0, p, 250.0, p, 500.0, p, p, 180.0];
        double totalElapsedMs = 0.0;
        int delivered = 0;
        int prev = 0;
        for (int f = 0; f < 60; f++)
        {
            double dt = frameDts[f % frameDts.Length];
            totalElapsedMs += dt;
            // Deliver incoming graphemes at exact sustained 150.0 graphemes/second (0.15 graphemes/ms)
            int targetDelivered = (int)Math.Floor(totalElapsedMs * 0.15);
            while (delivered < targetDelivered)
            {
                sb.Append((char)('a' + (delivered % 26)));
                delivered++;
            }
            pacer.Bind("m-sustained", sb.ToString(), streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
            var step = pacer.AdvanceFrame(dt, p, preferReducedMotion: false, isVisible: true);
            int delta = pacer.RevealedGraphemes - prev;
            Check(delta is 0 or 1 && step.RevealedDelta == delta, $"S2 150g/s dropped frame dt={dt}ms must NEVER burst >1 grapheme (got {delta})");
            prev = pacer.RevealedGraphemes;
        }
        double actualRateGps = delivered / (totalElapsedMs / 1000.0);
        Check(actualRateGps >= 149.0 && actualRateGps <= 151.0 && delivered > 900,
            $"S2 actually sustained 150 g/s incoming stream (got {actualRateGps:F1} g/s, delivered={delivered})");
    }

    // S3: Unicode Extended Grapheme Cluster integrity + strict monotonicity (never retracting committed graphemes like AB when 👨 -> 👨\u200D)
    {
        void AssertNoSplitClusterExposed(string full, string forbiddenPartial, string label)
        {
            var pacer = new StrictSingleGraphemePacer();
            int highWater = 0;
            for (int len = 1; len <= full.Length; len++)
            {
                string prefix = full[..len];
                pacer.Bind("u-" + label, prefix, streaming: true, isNewActiveStreamingItem: len == 1, preferReducedMotion: false);
                Check(pacer.RevealedGraphemes >= highWater, $"S3 {label}: committed grapheme count must NEVER retract on pure append (len={len})");
                for (int step = 0; step < 8; step++)
                {
                    pacer.AdvanceFrame(30.0, 16.67, preferReducedMotion: false, isVisible: true);
                    Check(pacer.RevealedGraphemes >= highWater, $"S3 {label}: revealed count strictly monotonic");
                    highWater = pacer.RevealedGraphemes;
                    string vis = pacer.VisibleText;
                    if (vis.Length > 0)
                    {
                        Check(!char.IsHighSurrogate(vis[^1]), $"S3 {label}: dangling high surrogate exposed at len={len}");
                        Check(vis[^1] != '\u200D', $"S3 {label}: trailing ZWJ exposed at len={len}");
                    }
                    Check(vis != forbiddenPartial, $"S3 {label}: forbidden partial cluster '{forbiddenPartial}' exposed at len={len}");
                }
            }
            pacer.Bind("u-" + label, full, streaming: false, isNewActiveStreamingItem: false, preferReducedMotion: false);
            Check(pacer.VisibleText == full, $"S3 {label}: finalization flushes 100% intact cluster");
        }

        AssertNoSplitClusterExposed("Ae\u0301!", "Ae", "combining-accent");
        AssertNoSplitClusterExposed("AB\ud83d\udc68\u200d\ud83d\udc69\u200d\ud83d\udc67\u200d\ud83d\udc66!", "AB\ud83d\udc68", "zwj-family");
        AssertNoSplitClusterExposed("AB\ud83d\udc68\u200d\ud83d\udc69\u200d\ud83d\udc67\u200d\ud83d\udc66!", "AB\ud83d\udc68\u200d\ud83d\udc69", "zwj-family-half");
        AssertNoSplitClusterExposed("F\ud83c\udde8\ud83c\uddf3!", "F\ud83c\udde8", "flag-cn");
        AssertNoSplitClusterExposed("F\ud83c\udde8\ud83c\uddf3\ud83c\uddfa\ud83c\uddf8!", "F\ud83c\udde8\ud83c\uddf3\ud83c\uddfa", "flag-cn-us");
        AssertNoSplitClusterExposed("W\ud83d\udc4b\ud83c\udffd!", "W\ud83d\udc4b", "skin-tone-wave");

        // Explicit regression for AB👨 -> AB👨\u200D -> AB👨\u200D\uD83D: "AB" must stay revealed and NEVER rewind to "A"!
        var mono = new StrictSingleGraphemePacer();
        mono.Bind("mono-zwj", "AB\ud83d\udc68", streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: false);
        for (int i = 0; i < 6; i++) mono.AdvanceFrame(24.0, 16.67, preferReducedMotion: false, isVisible: true);
        Check(mono.VisibleText == "AB" && mono.RevealedGraphemes == 2, "S3 AB revealed before trailing ZWJ arrives");
        mono.Bind("mono-zwj", "AB\ud83d\udc68\u200d", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(mono.VisibleText == "AB" && mono.RevealedGraphemes == 2, "S3 appending \\u200D keeps AB committed (never retracts to A)");
        mono.Bind("mono-zwj", "AB\ud83d\udc68\u200d\ud83d", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(mono.VisibleText == "AB" && mono.RevealedGraphemes == 2, "S3 appending high surrogate keeps AB committed");

        // Existing-snapshot ZWJ extension: opening "AB👨" commits 3 clusters; appending "\u200D" MUST NOT expose dangling ZWJ!
        var snapZwj = new StrictSingleGraphemePacer();
        snapZwj.Bind("snap-zwj", "AB\ud83d\udc68", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(snapZwj.VisibleText == "AB\ud83d\udc68", "S3 existing snapshot displays AB👨 cleanly");
        snapZwj.Bind("snap-zwj", "AB\ud83d\udc68\u200d", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(snapZwj.VisibleText == "AB\ud83d\udc68" && snapZwj.VisibleText[^1] != '\u200D',
            $"S3 extending existing snapshot AB👨 with \\u200D never exposes dangling ZWJ (got '{snapZwj.VisibleText}')");
        snapZwj.Bind("snap-zwj", "AB\ud83d\udc68\u200d\ud83d\udc69!", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(snapZwj.VisibleText == "AB\ud83d\udc68\u200d\ud83d\udc69", "S3 completed ZWJ cluster displays cleanly once formed");
    }

    // S4: Lifecycle & immediate flush (intact snapshot & rewrite without dropping final grapheme, selection start/end, multi-block non-ASCII consistency)
    {
        var pacer = new StrictSingleGraphemePacer();

        // Opening an already-streaming thread shows full snapshot intact (including ordinary final "!" — no off-by-one truncation!)
        pacer.Bind("existing-1", "Existing snapshot!", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(pacer.VisibleText == "Existing snapshot!", "S4 already-streaming thread opens intact without truncating final ordinary grapheme");
        pacer.Bind("existing-1", "Existing snapshot! New chunk\n", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        int beforeAppend = pacer.RevealedGraphemes;
        var sIdle = pacer.AdvanceFrame(200.0, 16.67, preferReducedMotion: false, isVisible: true);
        Check(sIdle.RevealedDelta == 0 && sIdle.KeepScheduling, "S4 idle restart initializes dt to 1 display period (no stale burst)");
        var sNext = pacer.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true);
        Check(sNext.RevealedDelta == 1 && pacer.RevealedGraphemes == beforeAppend + 1, "S4 subsequent append paces strictly +1 grapheme");

        // Offscreen item accumulates silently without running presentation frame animation
        int offBefore = pacer.RevealedGraphemes;
        var offStep = pacer.AdvanceFrame(24.0, 16.67, preferReducedMotion: false, isVisible: false);
        Check(!offStep.Changed && !offStep.KeepScheduling && pacer.RevealedGraphemes == offBefore, "S4 offscreen item skips frame animation");

        // Selection start flushes 100% immediately; selection end clears SelectionActive so subsequent appends pace again!
        Check(pacer.OnSelectionStarted() && pacer.VisibleText == "Existing snapshot! New chunk\n" && pacer.SelectionActive, "S4 selection start flushes 100% immediately");
        pacer.OnSelectionEnded();
        Check(!pacer.SelectionActive, "S4 OnSelectionEnded clears SelectionActive");
        pacer.Bind("existing-1", "Existing snapshot! New chunk\nAfter select\n", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(pacer.VisibleText == "Existing snapshot! New chunk\n", "S4 post-selection append paces instead of jumping");

        // Non-append rewrite replaces atomically WITHOUT dropping ordinary final grapheme "!"
        pacer.Bind("m-life", "Alpha beta\n", streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: false);
        pacer.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true);
        pacer.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true);
        Check(pacer.RevealedGraphemes == 1, "S4 fresh item advances to 1 grapheme");
        pacer.Bind("m-life", "Rewritten!", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(pacer.VisibleText == "Rewritten!", "S4 non-append rewrite renders intact 'Rewritten!' without dropping final grapheme");
        pacer.SetReducedMotion(true);
        pacer.SetReducedMotion(false);
        pacer.Bind("m-life", "Rewritten! More\n", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(pacer.VisibleText == "Rewritten!", "S4 ReducedMotion OFF keeps flushed text and paces only new appends");
        pacer.Bind("m-life", "Rewritten! More\n", streaming: false, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(pacer.VisibleText == "Rewritten! More\n", "S4 completion (streaming=false) flushes 100% immediately");

        // B-3: Active streaming Selection & Reduced Motion NEVER expose incomplete trailing clusters (e.g. lone RI 🇨)
        //      and NEVER miscount the cursor; exiting selection / disabling Reduced Motion then appending 🇳 advances strictly +1!
        var rmIncomplete = new StrictSingleGraphemePacer();
        rmIncomplete.Bind("b3-rm", "AB\ud83c\udde8", streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: true);
        Check(rmIncomplete.VisibleText == "AB" && rmIncomplete.GetVisibleBlocks()[0] == "AB" && rmIncomplete.RevealedGraphemes == 2,
            $"B-3 active streaming Reduced Motion hides lone RI and counts cursor=2 (vis='{rmIncomplete.VisibleText}', cur={rmIncomplete.RevealedGraphemes})");
        rmIncomplete.SetReducedMotion(false);
        rmIncomplete.Bind("b3-rm", "AB\ud83c\udde8\ud83c\uddf3!", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(rmIncomplete.VisibleText == "AB" && rmIncomplete.RevealedGraphemes == 2,
            "B-3 disabling Reduced Motion and appending 🇳! preserves cursor=2 before next frame");
        var rmStep1 = rmIncomplete.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true);
        var rmStep2 = rmIncomplete.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true);
        Check(rmStep1.RevealedDelta is 0 or 1 && rmStep2.RevealedDelta is 0 or 1
            && (rmStep1.RevealedDelta + rmStep2.RevealedDelta) == 1
            && rmIncomplete.RevealedGraphemes == 3 && rmIncomplete.VisibleText == "AB\ud83c\udde8\ud83c\uddf3",
            $"B-3 frames after disabling Reduced Motion reveal completed flag 🇨🇳 as strictly +1 (d1={rmStep1.RevealedDelta}, d2={rmStep2.RevealedDelta}, vis='{rmIncomplete.VisibleText}')");
        rmIncomplete.Bind("b3-rm", "AB\ud83c\udde8", streaming: false, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(rmIncomplete.VisibleText == "AB\ud83c\udde8" && rmIncomplete.RevealedGraphemes == 3,
            "B-3 finalized streaming=false exposes raw text unconditionally");

        var selIncomplete = new StrictSingleGraphemePacer();
        selIncomplete.Bind("b3-sel", "AB\ud83c\udde8", streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: false);
        selIncomplete.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true); // idle restart credit=0.69
        selIncomplete.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true); // reveals "A"
        Check(selIncomplete.VisibleText == "A" && selIncomplete.RevealedGraphemes == 1, "B-3 setup revealed 'A'");
        bool selFlushed = selIncomplete.OnSelectionStarted();
        Check(selFlushed && selIncomplete.VisibleText == "AB" && selIncomplete.GetVisibleBlocks()[0] == "AB" && selIncomplete.RevealedGraphemes == 2,
            $"B-3 selection on active streaming AB🇨 flushes only complete clusters ('AB', cursor=2), never lone 🇨 (vis='{selIncomplete.VisibleText}', cur={selIncomplete.RevealedGraphemes})");
        selIncomplete.Bind("b3-sel", "AB\ud83c\udde8", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        Check(selIncomplete.VisibleText == "AB" && selIncomplete.RevealedGraphemes == 2, "B-3 re-bind during selection keeps sanitized cursor=2");
        selIncomplete.OnSelectionEnded();
        selIncomplete.Bind("b3-sel", "AB\ud83c\udde8\ud83c\uddf3!", streaming: true, isNewActiveStreamingItem: false, preferReducedMotion: false);
        var selStep1 = selIncomplete.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true);
        var selStep2 = selIncomplete.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true);
        Check(selStep1.RevealedDelta is 0 or 1 && selStep2.RevealedDelta is 0 or 1
            && (selStep1.RevealedDelta + selStep2.RevealedDelta) == 1
            && selIncomplete.RevealedGraphemes == 3 && selIncomplete.VisibleText == "AB\ud83c\udde8\ud83c\uddf3",
            $"B-3 frames after ending selection reveal completed flag 🇨🇳 as strictly +1 (d1={selStep1.RevealedDelta}, d2={selStep2.RevealedDelta}, vis='{selIncomplete.VisibleText}')");

        // Non-ASCII multi-block consistency: ["e", "\u0301X"] MUST segment per-block (NEVER fuse cross-block into "e\u0301X"!)
        var mbPacer = new StrictSingleGraphemePacer();
        mbPacer.BindBlocks("mb-1", ["e", "\u0301X\n"], streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: false);
        Check(mbPacer.TotalGraphemes == 4 && mbPacer.SafeGraphemes == 4, "S4 multi-block segments each block independently (1 + 3 = 4 clusters)");
        int mbPrev = 0;
        for (int f = 0; f < 16 && mbPacer.RevealedGraphemes < 4; f++)
        {
            var mbStep = mbPacer.AdvanceFrame(24.0, 16.67, preferReducedMotion: false, isVisible: true);
            Check((mbPacer.RevealedGraphemes - mbPrev) is 0 or 1 && mbStep.RevealedDelta == mbPacer.RevealedGraphemes - mbPrev,
                "S4 multi-block shared budget advances strictly {0,1}");
            mbPrev = mbPacer.RevealedGraphemes;
        }
        var mbVis = mbPacer.GetVisibleBlocks();
        Check(mbVis[0] == "e" && mbVis[1] == "\u0301X\n", "S4 multi-block visible blocks match per-block segmentation exactly");

        var mbEmoji = new StrictSingleGraphemePacer();
        mbEmoji.BindBlocks("mb-2", ["A", "\ud83d\udc68\u200d\ud83d\udc69\u200d\ud83d\udc67\u200d\ud83d\udc66", "\ud83c\udde8\ud83c\uddf3\n"], streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: false);
        Check(mbEmoji.TotalGraphemes == 4, "S4 multi-block emoji counts 1 + 1 + 2 = 4 atomic clusters");
        while (mbEmoji.RevealedGraphemes < 2) mbEmoji.AdvanceFrame(24.0, 16.67, preferReducedMotion: false, isVisible: true);
        var mbEmojiVis = mbEmoji.GetVisibleBlocks();
        Check(mbEmojiVis[0] == "A" && mbEmojiVis[1] == "\ud83d\udc68\u200d\ud83d\udc69\u200d\ud83d\udc67\u200d\ud83d\udc66" && mbEmojiVis[2] == "",
            "S4 multi-block emoji reveals family ZWJ atomically as 2nd grapheme across block boundary");
    }

    // S5 & S6: Confirmed-only partial closing fence suppression, >600 frozen blocks LRU anti-thrashing, 6k-char incremental Markdown, multiline & nested reference definitions
    {
        // Confirmed closing fence is suppressed cleanly; ordinary code line ``x or ```x is NOT withheld and does NOT prematurely close fence!
        Check(IncrementalMarkdownEngine.StripConfirmedPartialClosingFence("```csharp\nint x = 1;\n``", "```csharp\nint x = 1;\n```\n") == "```csharp\nint x = 1;\n",
            "S5 strips partial backtick closer when full text confirms closing fence");
        Check(IncrementalMarkdownEngine.StripConfirmedPartialClosingFence("```csharp\nint x = 1;\n``", "```csharp\nint x = 1;\n``x = 2;\n") == "```csharp\nint x = 1;\n``",
            "S5 does NOT withhold ordinary code starting with backticks (prevents multi-char burst when x arrives)");
        Check(IncrementalMarkdownEngine.StripConfirmedPartialClosingFence("~~~\ncode\n~~", "~~~\ncode\n~~~\n") == "~~~\ncode\n",
            "S5 strips confirmed partial tilde closer");

        var mdFence = new IncrementalMarkdownEngine();
        string fullNotCloser = "```csharp\nint a = 1;\n```x = 2;\n```";
        var at3Ticks = mdFence.Parse("```csharp\nint a = 1;\n```", isStreaming: true, configKey: "assistant", fullAuthoritativeSource: fullNotCloser);
        Check(at3Ticks.TailBlocks.Count == 1 && at3Ticks.TailBlocks[0].Kind == MarkdownBlockKind.CodeFence && at3Ticks.TailBlocks[0].CodeBody.EndsWith("```", StringComparison.Ordinal),
            "S5 ``` prefix of ```x keeps fence OPEN and renders ``` as code without prematurely closing or bursting 4 chars");

        // Ref-def fallback document ALSO preserves ```x non-closing fence behavior during active streaming!
        string refWithFenceFull = "See [Ref][r1]\n\n[r1]: https://kite.invalid/r1\n\n```csharp\nint a = 1;\n```x = 2;\n```";
        var refAt3Ticks = mdFence.Parse("See [Ref][r1]\n\n[r1]: https://kite.invalid/r1\n\n```csharp\nint a = 1;\n```",
            isStreaming: true, configKey: "assistant", fullAuthoritativeSource: refWithFenceFull);
        Check(refAt3Ticks.UsedReferenceFallback && refAt3Ticks.TailBlocks.Any(b => b.Kind == MarkdownBlockKind.CodeFence && b.CodeBody.EndsWith("```", StringComparison.Ordinal)),
            "S5 ref-def fallback keeps ``` prefix of ```x OPEN as code without prematurely closing or bursting");

        var md = new IncrementalMarkdownEngine();
        var seededFinal = md.Parse("# Seeded\n\nFinalized doc stays cached.", isStreaming: false, configKey: "assistant");
        Check(md.FinalizedDocCacheCount == 1, "S6 finalized doc cached");

        // Build >6,000-char streaming Markdown doc AND verify >2,100 distinct frozen blocks (exceeding global 2,048 LRU!)
        // incur ZERO frozen-prefix re-parses via per-document previousResult prefix reuse!
        var docBuilder = new System.Text.StringBuilder();
        for (int s = 1; s <= 540; s++)
        {
            docBuilder.Append($"## Section {s}\n\n");
            docBuilder.Append($"Paragraph {s} with **bold** and `inline_{s}` plus https://example.invalid/long/unbroken/url/segment/{s}/abcdefghijklmnopqrstuvwxyz0123456789.\n\n");
            docBuilder.Append($"```markdown\n[fake-{s}]: https://ignored.inside.fence/{s}\nvar code_{s} = {s};\n```\n\n");
            docBuilder.Append($"| ColA | ColB |\n| --- | --- |\n| r{s} | val{s} |\n\n");
        }
        string full6k = docBuilder.ToString() + "Final streaming tail paragraph growing";
        Check(full6k.Length > 6000, $"S6 test doc > 6k chars (got {full6k.Length})");

        using var coreAuthDoc = JsonSerializer.SerializeToDocument(new { id = "auth-6k", role = "Assistant", blocks = new[] { new { Text = new { text = full6k } } } });
        var authPacer = new StrictSingleGraphemePacer();
        authPacer.Bind("auth-6k", coreAuthDoc.RootElement.Array("blocks").First().Field("Text").Text("text"), streaming: true, isNewActiveStreamingItem: true, preferReducedMotion: false);
        authPacer.AdvanceFrame(16.67, 16.67, preferReducedMotion: false, isVisible: true);
        Check(coreAuthDoc.RootElement.Array("blocks").First().Field("Text").Text("text") == full6k && authPacer.VisibleText.Length < full6k.Length,
            "S6 presentation reveal cursor never mutates Rust Core authoritative item text");

        string prefix6k = full6k[..^20];
        var prevResult = md.Parse(prefix6k, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: full6k);
        Check(prevResult.StablePrefix + prevResult.OpenTail == prefix6k, "S6 exact stablePrefix + openTail == source invariant");
        Check(!prevResult.UsedReferenceFallback, "S6 pseudo [fake]: inside code fence does NOT trigger reference fallback");
        Check(prevResult.StableBlocks.Count > 2100, $"S6 frozen prefix > 2,100 distinct blocks exceeding global LRU (got {prevResult.StableBlocks.Count})");

        long parsedBeforeTailAppends = md.TotalStableBlocksParsed;
        int frozenCount = prevResult.StableBlocks.Count;
        for (int k = 19; k >= 0; k--)
        {
            string stepText = full6k[..^k];
            prevResult = md.Parse(stepText, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: full6k, previousResult: prevResult);
            Check(prevResult.StablePrefix + prevResult.OpenTail == stepText, "S6 round-trip invariant preserved on every streaming append");
            Check(prevResult.ParsedStableBlocks == 0 && prevResult.ReusedStableBlocks == frozenCount,
                $"S6 zero frozen-prefix re-parses even across >2,100 frozen blocks (parsed={prevResult.ParsedStableBlocks}, reused={prevResult.ReusedStableBlocks})");
        }
        Check(md.TotalStableBlocksParsed == parsedBeforeTailAppends, "S6 total stable block parse count did not increase during tail streaming");

        // §4.1.2 FIRST equivalent streaming->finalized transition MUST promote directly with ZERO new parses!
        long promoCountBeforeFirstFinal = md.TotalFinalizedPromotions;
        var finalized6k = md.Parse(full6k, isStreaming: false, configKey: "assistant", previousResult: prevResult);
        Check(finalized6k.ParsedStableBlocks == 0
            && finalized6k.ReusedStableBlocks == prevResult.TotalBlockCount
            && md.TotalStableBlocksParsed == parsedBeforeTailAppends
            && md.TotalFinalizedPromotions == promoCountBeforeFirstFinal + 1,
            $"S6 first equivalent streaming->finalized transition promotes directly with 0 new parses (parsed={finalized6k.ParsedStableBlocks})");
        var promoted6k = md.Parse(full6k, isStreaming: false, configKey: "assistant");
        Check(promoted6k.ParsedStableBlocks == 0 && md.TotalFinalizedPromotions == promoCountBeforeFirstFinal + 2, "S6 subsequent finalized cache hit incurs 0 parses");

        long promoBefore = md.TotalFinalizedPromotions;
        _ = md.Parse("# Seeded\n\nFinalized doc stays cached.", isStreaming: false, configKey: "assistant");
        Check(md.TotalFinalizedPromotions == promoBefore + 1, "S6 streaming churn never evicts finalized document cache");

        // Reference link definitions: top-level, multiline destination, cross-line label, blockquote-nested, and list-nested all trigger fallback!
        var refDoc = md.Parse("See [Guide][ref1] now.\n\n[ref1]: https://kite.invalid/spec", isStreaming: false, configKey: "assistant");
        Check(refDoc.UsedReferenceFallback && refDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://kite.invalid/spec")),
            "S6 top-level reference definition triggers fallback resolution");

        var multiRefDoc = md.Parse("See [Multi][ml] now.\n\n[ml]:\n  https://kite.invalid/multi", isStreaming: false, configKey: "assistant");
        Check(multiRefDoc.UsedReferenceFallback && multiRefDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://kite.invalid/multi")),
            "S6 multiline destination reference definition triggers fallback resolution");

        var crossLineLabelDoc = md.Parse("See [Cross][multi line] now.\n\n[multi\nline]: https://kite.invalid/crossline", isStreaming: false, configKey: "assistant");
        Check(crossLineLabelDoc.UsedReferenceFallback && crossLineLabelDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://kite.invalid/crossline")),
            "S6 cross-line [multi\\nline]: reference label triggers fallback resolution");

        var quoteRefDoc = md.Parse("See [Quoted][bq] now.\n\n> [bq]: https://kite.invalid/quote", isStreaming: false, configKey: "assistant");
        Check(quoteRefDoc.UsedReferenceFallback && quoteRefDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://kite.invalid/quote")),
            "S6 blockquote-nested reference definition triggers fallback resolution");

        var listRefDoc = md.Parse("See [Listed][li] now.\n\n- [li]: https://kite.invalid/list", isStreaming: false, configKey: "assistant");
        Check(listRefDoc.UsedReferenceFallback && listRefDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://kite.invalid/list")),
            "S6 list-nested reference definition triggers fallback resolution");

        // B-1: Open streaming line Markdown re-parse & reference-link retro-expansion NEVER jump rendered visible text by >1 grapheme!
        static string RenderVisibleMarkdownText(IncrementalMarkdownResult parsed, bool isStreaming)
        {
            var sb = new System.Text.StringBuilder();
            foreach (var b in parsed.StableBlocks.Concat(parsed.TailBlocks))
            {
                if (b.Kind == MarkdownBlockKind.CodeFence) sb.Append(b.CodeBody);
                else if (b.Kind == MarkdownBlockKind.ThematicBreak) continue;
                else
                {
                    foreach (var span in b.Inlines)
                    {
                        if (span.Kind == MarkdownInlineKind.Link)
                        {
                            sb.Append(MarkdownLinkPolicy.Classify(span.Text, span.Target, isStreaming).DisplayText);
                        }
                        else
                        {
                            sb.Append(span.Text);
                        }
                    }
                }
            }
            return sb.ToString().Replace("\r", "", StringComparison.Ordinal).Replace("\n", "", StringComparison.Ordinal);
        }

        string[] openLineCases =
        [
            "------xyz",
            "***xyz",
            "___xyz",
            "- - -x",
            "* * *x",
            "Title\n---x",
            "Title\n===x",
            "```foo```",
            "# Title ###xy",
            "[id]: https://example.org xy",
            "[read][id]\n\n[id]: reads!",
            "[read][id]\n\n[id]: reads\n",
            "[read][id] [read][id]\n\n[id]: very-long-relative-target\n",
            "[read][id]\n\n[id]: https://example.org xy\n",
        ];
        foreach (string sample in openLineCases)
        {
            var streamMd = new IncrementalMarkdownEngine();
            IncrementalMarkdownResult? prevRes = null;
            int prevVisLen = 0;
            for (int len = 1; len <= sample.Length; len++)
            {
                string prefix = sample[..len];
                prevRes = streamMd.Parse(prefix, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: sample, previousResult: prevRes);
                string vis = RenderVisibleMarkdownText(prevRes, isStreaming: true);
                int delta = vis.Length - prevVisLen;
                Check(delta <= 1, $"B-1 open-line streaming '{sample}' at len={len} ('{prefix}') jumped visible text by +{delta} ('{vis}')");
                prevVisLen = vis.Length;
            }
            // Also verify chunked arrival where fullAuthoritativeSource equals prefix (network hasn't sent suffix yet!)
            var chunkMd = new IncrementalMarkdownEngine();
            IncrementalMarkdownResult? chunkPrev = null;
            int chunkPrevLen = 0;
            for (int len = 1; len <= sample.Length; len++)
            {
                string prefix = sample[..len];
                chunkPrev = chunkMd.Parse(prefix, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: prefix, previousResult: chunkPrev);
                string vis = RenderVisibleMarkdownText(chunkPrev, isStreaming: true);
                int delta = vis.Length - chunkPrevLen;
                Check(delta <= 1, $"B-1 chunked streaming '{sample}' at len={len} jumped visible text by +{delta} ('{vis}')");
                chunkPrevLen = vis.Length;
            }
        }
        // Finalized non-HTTP reference link still surfaces N-1 readable fallback after streaming finishes!
        var streamRetroRef = md.Parse("[read][id]\n\n[id]: reads\n", isStreaming: true, configKey: "assistant", fullAuthoritativeSource: "[read][id]\n\n[id]: reads\n");
        Check(streamRetroRef.HasTemporaryStreamingTransform && RenderVisibleMarkdownText(streamRetroRef, isStreaming: true) == "read",
            "B-1 active streaming keeps non-HTTP ref link label stable ('read') without retro-expanding");
        var finalRetroRef = md.Parse("[read][id]\n\n[id]: reads\n", isStreaming: false, configKey: "assistant", previousResult: streamRetroRef);
        Check(RenderVisibleMarkdownText(finalRetroRef, isStreaming: false) == "read (reads)",
            "B-1/N-1 finalized non-HTTP ref link expands readable fallback ('read (reads)') cleanly");

        // Finalized thematic break (streaming=false) still renders as ThematicBreak immediately (and streaming->finalized re-parses when deferred!).
        var streamDash = md.Parse("------", isStreaming: true, configKey: "assistant", fullAuthoritativeSource: "------");
        Check(streamDash.HasTemporaryStreamingTransform && streamDash.TailBlocks[0].Kind == MarkdownBlockKind.Paragraph,
            "B-1 unterminated streaming '------' stays Paragraph while streaming");
        var finalDash = md.Parse("------", isStreaming: false, configKey: "assistant", previousResult: streamDash);
        Check(finalDash.StableBlocks.Count == 1 && finalDash.StableBlocks[0].Kind == MarkdownBlockKind.ThematicBreak,
            "B-1 finalized '------' resolves to ThematicBreak cleanly without promoting temporary streaming Paragraph");

        // B-6: Reference-definition scanner & SplitTopLevelRawBlocks share unified container-stack hierarchy!
        var bqExitDoc = md.Parse("[read][id]\n\n> ```\n> code\n\n[id]: https://example.org", isStreaming: false, configKey: "assistant");
        Check(bqExitDoc.UsedReferenceFallback
            && bqExitDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Text == "read" && i.Target == "https://example.org")),
            "B-6 blockquote-owned fence exits on blank line so trailing [id] resolves as reference definition");

        var reverseBqFalseCloserDoc = md.Parse("```\n> ```\n[fake]: https://example.org\n```", isStreaming: false, configKey: "assistant");
        Check(!reverseBqFalseCloserDoc.UsedReferenceFallback,
            "B-6 '> ```' inside top-level fence MUST NOT close fence or expose [fake] as reference definition");

        var reverseListFalseCloserDoc = md.Parse("```\n- ```\n[fake]: https://example.org\n```", isStreaming: false, configKey: "assistant");
        Check(!reverseListFalseCloserDoc.UsedReferenceFallback,
            "B-6 '- ```' inside top-level fence MUST NOT close fence or expose [fake] as reference definition");

        var listExitDoc = md.Parse("[read][id]\n\n- ```\n  code\n\n[id]: https://example.org", isStreaming: false, configKey: "assistant");
        Check(listExitDoc.UsedReferenceFallback
            && listExitDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Text == "read" && i.Target == "https://example.org")),
            "B-6 list-owned fence exits on unindented line so trailing [id] resolves as reference definition");

        var listContFenceDoc = md.Parse("[read][id]\n\n- item\n  ~~~\n  code\n[id]: https://example.org\n正文", isStreaming: false, configKey: "assistant");
        Check(listContFenceDoc.UsedReferenceFallback
            && listContFenceDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Text == "read" && i.Target == "https://example.org"))
            && listContFenceDoc.StableBlocks.All(b => b.Kind != MarkdownBlockKind.CodeFence)
            && listContFenceDoc.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.Paragraph && RenderVisibleMarkdownText(listContFenceDoc, false).Contains("正文", StringComparison.Ordinal)),
            "B-6 list-continuation indented fence exits on unindented [id] without swallowing [id] or body '正文' into a top-level code fence");

        var listContBlankFenceDoc = md.Parse("[read][id]\n\n- item\n\n  ~~~\n  code\n[id]: https://example.org\n正文", isStreaming: false, configKey: "assistant");
        Check(listContBlankFenceDoc.UsedReferenceFallback
            && listContBlankFenceDoc.StableBlocks.All(b => b.Kind != MarkdownBlockKind.CodeFence)
            && RenderVisibleMarkdownText(listContBlankFenceDoc, false).Contains("正文", StringComparison.Ordinal),
            "B-6 list-continuation indented fence after blank line stays owned by list item and preserves trailing body");

        var listContNoRefDoc = md.Parse("- item\n  ~~~\n  code\n正文", isStreaming: false, configKey: "assistant");
        Check(!listContNoRefDoc.UsedReferenceFallback
            && listContNoRefDoc.StableBlocks.Count == 2
            && listContNoRefDoc.StableBlocks[0].Kind == MarkdownBlockKind.ListItem
            && listContNoRefDoc.StableBlocks[1].Kind == MarkdownBlockKind.Paragraph
            && RenderVisibleMarkdownText(listContNoRefDoc, false).Contains("正文", StringComparison.Ordinal),
            "B-6 list-continuation indented fence without ref-defs keeps fence inside ListItem and preserves body as Paragraph");

        var listIndentedInsideFenceDoc = md.Parse("- ```\n  code\n\n  [fake]: https://example.org\n  ```", isStreaming: false, configKey: "assistant");
        Check(!listIndentedInsideFenceDoc.UsedReferenceFallback,
            "B-6 indented [fake] after blank line inside list-owned fence stays inside fence");

        var nestedBqExitDoc = md.Parse("[read][id]\n\n> > ```\n> code\n[id]: https://example.org", isStreaming: false, configKey: "assistant");
        Check(nestedBqExitDoc.UsedReferenceFallback
            && nestedBqExitDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org")),
            "B-6 nested blockquote exit closes inner fence and resolves trailing [id]");

        var bqImmediateExitDoc = md.Parse("[read][id]\n\n> ```\n> code\n[id]: https://example.org", isStreaming: false, configKey: "assistant");
        Check(bqImmediateExitDoc.UsedReferenceFallback
            && bqImmediateExitDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org")),
            "B-6 blockquote exit without blank line closes fence and resolves trailing [id]");

        // B-6 sibling list item switches (unordered, ordered, nested inside blockquote & nested list) reset inParagraph!
        var siblingUnorderedDoc = md.Parse("[read][id]\n\n- item\n- [id]: https://example.org\n- tail", isStreaming: false, configKey: "assistant");
        Check(siblingUnorderedDoc.UsedReferenceFallback
            && siblingUnorderedDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && RenderVisibleMarkdownText(siblingUnorderedDoc, false).Contains("tail", StringComparison.Ordinal),
            "B-6 unordered sibling list switch (- item\\n- [id]: ...) resets paragraph state and resolves [id]");

        var siblingOrderedDoc = md.Parse("[read][id]\n\n1. item\n2. [id]: https://example.org\n3. tail", isStreaming: false, configKey: "assistant");
        Check(siblingOrderedDoc.UsedReferenceFallback
            && siblingOrderedDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && RenderVisibleMarkdownText(siblingOrderedDoc, false).Contains("tail", StringComparison.Ordinal),
            "B-6 ordered sibling list switch (1. item\\n2. [id]: ...) resets paragraph state and resolves [id]");

        var siblingInBqDoc = md.Parse("[read][id]\n\n> - item\n> - [id]: https://example.org\n> - tail", isStreaming: false, configKey: "assistant");
        Check(siblingInBqDoc.UsedReferenceFallback
            && siblingInBqDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && RenderVisibleMarkdownText(siblingInBqDoc, false).Contains("tail", StringComparison.Ordinal),
            "B-6 sibling list switch inside blockquote (> - item\\n> - [id]: ...) resets paragraph state and resolves [id]");

        var siblingNestedListDoc = md.Parse("[read][id]\n\n- outer\n  - inner1\n  - [id]: https://example.org", isStreaming: false, configKey: "assistant");
        Check(siblingNestedListDoc.UsedReferenceFallback
            && siblingNestedListDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org")),
            "B-6 nested sibling list switch resets paragraph state and resolves [id]");

        var sameItemContNotRefDoc = md.Parse("[read][id]\n\n- item\n  [id]: https://example.org", isStreaming: false, configKey: "assistant");
        Check(!sameItemContNotRefDoc.UsedReferenceFallback,
            "B-6 indented continuation of same list item's paragraph still cannot be interrupted by [id]:");

        // B-7: Strict CommonMark §4.7 link-reference-definition parsing NEVER drops subsequent ordinary body lines!
        string b7NoBlank = "[id]: https://example.org\n这行必须保留";
        var b7Final = md.Parse(b7NoBlank, isStreaming: false, configKey: "assistant");
        Check(b7Final.UsedReferenceFallback && RenderVisibleMarkdownText(b7Final, isStreaming: false) == "这行必须保留",
            $"B-7 finalized ref-def followed immediately by body line preserves '这行必须保留' (got '{RenderVisibleMarkdownText(b7Final, false)}')");
        var b7Streaming = md.Parse(b7NoBlank, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: b7NoBlank);
        Check(RenderVisibleMarkdownText(b7Streaming, isStreaming: true) == "这行必须保留",
            $"B-7 streaming ref-def followed immediately by body line preserves '这行必须保留' (got '{RenderVisibleMarkdownText(b7Streaming, true)}')");

        var b7MultiDest = md.Parse("[read][id]\n\n[id]:\n  https://example.org\n这行必须保留", isStreaming: false, configKey: "assistant");
        Check(b7MultiDest.UsedReferenceFallback
            && b7MultiDest.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && RenderVisibleMarkdownText(b7MultiDest, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 two-line label+destination ref-def consumes only lines 1-2 and preserves line 3 body");

        var b7ValidTitle = md.Parse("[read][id]\n\n[id]: https://example.org\n\"My Title\"\n这行必须保留", isStreaming: false, configKey: "assistant");
        Check(b7ValidTitle.UsedReferenceFallback
            && b7ValidTitle.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && !RenderVisibleMarkdownText(b7ValidTitle, false).Contains("My Title", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7ValidTitle, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 valid full-line delimited title is consumed while subsequent body line stays intact");

        var b7TrailingAfterTitle = md.Parse("[read][id]\n\n[id]: https://example.org\n\"Not a title\" extra\n这行必须保留", isStreaming: false, configKey: "assistant");
        Check(b7TrailingAfterTitle.UsedReferenceFallback
            && RenderVisibleMarkdownText(b7TrailingAfterTitle, false).Contains("\"Not a title\" extra", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7TrailingAfterTitle, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 next line with trailing text after quotes is NOT consumed as title and stays intact");

        var b7InvalidSameLineJunk = md.Parse("[read][id]\n\n[id]: https://example.org xy", isStreaming: false, configKey: "assistant");
        Check(!b7InvalidSameLineJunk.UsedReferenceFallback
            && RenderVisibleMarkdownText(b7InvalidSameLineJunk, false).Contains("[id]: https://example.org xy", StringComparison.Ordinal),
            "B-7 CommonMark §4.7 rejects invalid trailing text on destination line ([id]: url xy)");

        var b7ConsecutiveRefs = md.Parse("[a][1] [b][2]\n\n[1]: https://a.invalid\n[2]: https://b.invalid\n这行必须保留", isStreaming: false, configKey: "assistant");
        Check(b7ConsecutiveRefs.UsedReferenceFallback
            && b7ConsecutiveRefs.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://a.invalid"))
            && b7ConsecutiveRefs.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://b.invalid"))
            && RenderVisibleMarkdownText(b7ConsecutiveRefs, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 consecutive ref-defs without blank lines resolve both links and preserve trailing body line");

        var b7CannotInterruptPara = md.Parse("First paragraph line\n[id]: https://example.org", isStreaming: false, configKey: "assistant");
        Check(!b7CannotInterruptPara.UsedReferenceFallback
            && RenderVisibleMarkdownText(b7CannotInterruptPara, false).Contains("[id]: https://example.org", StringComparison.Ordinal),
            "B-7 CommonMark §4.7 ref-def cannot interrupt an active paragraph");

        // B-7 multi-line title probing MUST terminate on ANY CommonMark block interruptor (fenced code, ATX heading, HR, quote, list)!
        var b7NextLineTitleFenceDoc = md.Parse("[read][id]\n\n[id]: https://example.org\n\"开始\n~~~\ncode\n~~~\n结束\"", isStreaming: false, configKey: "assistant");
        Check(b7NextLineTitleFenceDoc.UsedReferenceFallback
            && b7NextLineTitleFenceDoc.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.CodeFence && b.CodeBody == "code")
            && RenderVisibleMarkdownText(b7NextLineTitleFenceDoc, false).Contains("\"开始", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7NextLineTitleFenceDoc, false).Contains("结束\"", StringComparison.Ordinal),
            "B-7 next-line multi-line title interrupted by ~~~ fence does NOT swallow code block or surrounding text");

        var b7SameLineTitleHeadingDoc = md.Parse("[read][id]\n\n[id]: https://example.org \"开始\n# 标题\n结束\"", isStreaming: false, configKey: "assistant");
        Check(!b7SameLineTitleHeadingDoc.UsedReferenceFallback
            && b7SameLineTitleHeadingDoc.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.Heading)
            && RenderVisibleMarkdownText(b7SameLineTitleHeadingDoc, false).Contains("标题", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7SameLineTitleHeadingDoc, false).Contains("结束\"", StringComparison.Ordinal),
            "B-7 same-line multi-line title interrupted by ATX # heading aborts ref-def and preserves heading + body");

        var b7TitleListInterruptDoc = md.Parse("[read][id]\n\n[id]: https://example.org\n\"开始\n- list item\n结束\"", isStreaming: false, configKey: "assistant");
        Check(b7TitleListInterruptDoc.UsedReferenceFallback
            && b7TitleListInterruptDoc.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.ListItem)
            && RenderVisibleMarkdownText(b7TitleListInterruptDoc, false).Contains("list item", StringComparison.Ordinal),
            "B-7 next-line multi-line title interrupted by list item preserves list item and body");

        var b7TitleQuoteInterruptDoc = md.Parse("[read][id]\n\n[id]: https://example.org\n\"开始\n> quoted\n结束\"", isStreaming: false, configKey: "assistant");
        Check(b7TitleQuoteInterruptDoc.UsedReferenceFallback
            && b7TitleQuoteInterruptDoc.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.BlockQuote)
            && RenderVisibleMarkdownText(b7TitleQuoteInterruptDoc, false).Contains("quoted", StringComparison.Ordinal),
            "B-7 next-line multi-line title interrupted by blockquote preserves blockquote and body");

        var b7TitleHrInterruptDoc = md.Parse("[read][id]\n\n[id]: https://example.org\n\"开始\n***\n结束\"", isStreaming: false, configKey: "assistant");
        Check(b7TitleHrInterruptDoc.UsedReferenceFallback
            && b7TitleHrInterruptDoc.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.ThematicBreak)
            && RenderVisibleMarkdownText(b7TitleHrInterruptDoc, false).Contains("结束\"", StringComparison.Ordinal),
            "B-7 next-line multi-line title interrupted by thematic break (***) preserves HR and body");

        var b7LegitMultiLineTitleDoc = md.Parse("[read][id]\n\n[id]: https://example.org\n\"Line one\nLine two\"\n这行必须保留", isStreaming: false, configKey: "assistant");
        Check(b7LegitMultiLineTitleDoc.UsedReferenceFallback
            && b7LegitMultiLineTitleDoc.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && !RenderVisibleMarkdownText(b7LegitMultiLineTitleDoc, false).Contains("Line one", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7LegitMultiLineTitleDoc, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 legitimate multi-line title without block interruptors still parses cleanly while keeping trailing body");

        var b7LegitSameLineMultiLineTitleDoc = md.Parse("[read][id]\n\n[id]: https://example.org \"Line one\nLine two\"\n这行必须保留", isStreaming: false, configKey: "assistant");
        Check(b7LegitSameLineMultiLineTitleDoc.UsedReferenceFallback
            && !RenderVisibleMarkdownText(b7LegitSameLineMultiLineTitleDoc, false).Contains("Line one", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7LegitSameLineMultiLineTitleDoc, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 legitimate same-line multi-line title without block interruptors still parses cleanly while keeping trailing body");

        // B-7 CommonMark §5.2 paragraph-interruption alignment: "2. ..." and empty markers ("-", "1.", "-   ", "1.   ")
        // NEVER interrupt multi-line ref-def labels or titles, while genuine non-empty "1. item" / "- item" DO interrupt
        // (tested in BOTH finalized and streaming states!).
        string b7CrossLineNumLabel = "[read][chapter 2. notes]\n\n[chapter\n2. notes]: https://example.org\n这行必须保留\n";
        var b7CrossLineNumFinal = md.Parse(b7CrossLineNumLabel, isStreaming: false, configKey: "assistant");
        Check(b7CrossLineNumFinal.UsedReferenceFallback
            && b7CrossLineNumFinal.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && RenderVisibleMarkdownText(b7CrossLineNumFinal, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 finalized cross-line label '[chapter\\n2. notes]: url' resolves without treating '2.' as block interruptor");
        var b7CrossLineNumStream = md.Parse(b7CrossLineNumLabel, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: b7CrossLineNumLabel);
        Check(b7CrossLineNumStream.UsedReferenceFallback
            && b7CrossLineNumStream.TailBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && RenderVisibleMarkdownText(b7CrossLineNumStream, true).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 streaming cross-line label '[chapter\\n2. notes]: url' resolves cleanly and preserves body");

        string b7TitleOrdered2 = "[read][id]\n\n[id]: https://example.org \"Line one\n2. Second line\"\n这行必须保留\n";
        var b7TitleOrdered2Final = md.Parse(b7TitleOrdered2, isStreaming: false, configKey: "assistant");
        Check(b7TitleOrdered2Final.UsedReferenceFallback
            && b7TitleOrdered2Final.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
            && !RenderVisibleMarkdownText(b7TitleOrdered2Final, false).Contains("Second line", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7TitleOrdered2Final, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 finalized multi-line title with '2. Second line' parses cleanly and keeps trailing body");
        var b7TitleOrdered2Stream = md.Parse(b7TitleOrdered2, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: b7TitleOrdered2);
        Check(b7TitleOrdered2Stream.UsedReferenceFallback
            && !RenderVisibleMarkdownText(b7TitleOrdered2Stream, true).Contains("Second line", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7TitleOrdered2Stream, true).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 streaming multi-line title with '2. Second line' parses cleanly and keeps trailing body");

        // Empty non-Setext list markers ("+", "+   ", "*", "*   ", "1.", "1.   ", "1)", "1)   ") NEVER interrupt multi-line titles!
        foreach (string emptyMarker in new[] { "+", "+   ", "*", "*   ", "1.", "1.   ", "1)", "1)   " })
        {
            string docText = $"[read][id]\n\n[id]: https://example.org\n\"Line one\n{emptyMarker}\nLine three\"\n这行必须保留\n";
            var finEmpty = md.Parse(docText, isStreaming: false, configKey: "assistant");
            Check(finEmpty.UsedReferenceFallback
                && !RenderVisibleMarkdownText(finEmpty, false).Contains("Line three", StringComparison.Ordinal)
                && RenderVisibleMarkdownText(finEmpty, false).Contains("这行必须保留", StringComparison.Ordinal),
                $"B-7 finalized empty marker '{emptyMarker}' does NOT interrupt multi-line title");
            var strEmpty = md.Parse(docText, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: docText);
            Check(strEmpty.UsedReferenceFallback
                && !RenderVisibleMarkdownText(strEmpty, true).Contains("Line three", StringComparison.Ordinal)
                && RenderVisibleMarkdownText(strEmpty, true).Contains("这行必须保留", StringComparison.Ordinal),
                $"B-7 streaming empty marker '{emptyMarker}' does NOT interrupt multi-line title");
        }

        // CommonMark §4.3 Setext underlines ("===", "---", bare "-") after a non-blank line DO interrupt multi-line titles!
        foreach (string setextUnderline in new[] { "===", "---", "-" })
        {
            string docText = $"[read][id]\n\n[id]: https://example.org\n\"Line one\n{setextUnderline}\nLine three\"\nbody\n";
            var finSetext = md.Parse(docText, isStreaming: false, configKey: "assistant");
            string finVis = RenderVisibleMarkdownText(finSetext, false);
            Check(finSetext.UsedReferenceFallback
                && finSetext.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.Heading)
                && finVis.Contains("\"Line one", StringComparison.Ordinal)
                && finVis.Contains("Line three\"", StringComparison.Ordinal)
                && finVis.Contains("body", StringComparison.Ordinal),
                $"B-7 finalized Setext underline '{setextUnderline}' interrupts multi-line title and preserves heading + body (got '{finVis}')");
            var strSetext = md.Parse(docText, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: docText);
            string strVis = RenderVisibleMarkdownText(strSetext, true);
            Check(strSetext.UsedReferenceFallback
                && strSetext.TailBlocks.Any(b => b.Kind == MarkdownBlockKind.Heading)
                && strVis.Contains("\"Line one", StringComparison.Ordinal)
                && strVis.Contains("Line three\"", StringComparison.Ordinal)
                && strVis.Contains("body", StringComparison.Ordinal),
                $"B-7 streaming Setext underline '{setextUnderline}' interrupts multi-line title and preserves heading + body (got '{strVis}')");
        }

        // GFM §4.10 real 2-line tables ("| col |\n| --- |") DO interrupt multi-line titles,
        // while ordinary single-line pipe text ("a | b") without a delimiter row does NOT!
        string b7TableDoc = "[read][id]\n\n[id]: https://example.org\n\"Line one\n| col |\n| --- |\nLine three\"\nbody\n";
        var b7TableFinal = md.Parse(b7TableDoc, isStreaming: false, configKey: "assistant");
        string b7TableFinalVis = RenderVisibleMarkdownText(b7TableFinal, false);
        Check(b7TableFinal.UsedReferenceFallback
            && b7TableFinal.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.TableRow)
            && b7TableFinalVis.Contains("\"Line one", StringComparison.Ordinal)
            && b7TableFinalVis.Contains("col", StringComparison.Ordinal)
            && b7TableFinalVis.Contains("Line three\"", StringComparison.Ordinal)
            && b7TableFinalVis.Contains("body", StringComparison.Ordinal),
            $"B-7 finalized 2-line GFM table interrupts multi-line title and preserves Line one + table + body (got '{b7TableFinalVis}')");
        var b7TableStream = md.Parse(b7TableDoc, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: b7TableDoc);
        string b7TableStreamVis = RenderVisibleMarkdownText(b7TableStream, true);
        Check(b7TableStream.UsedReferenceFallback
            && b7TableStream.TailBlocks.Any(b => b.Kind == MarkdownBlockKind.TableRow)
            && b7TableStreamVis.Contains("\"Line one", StringComparison.Ordinal)
            && b7TableStreamVis.Contains("col", StringComparison.Ordinal)
            && b7TableStreamVis.Contains("Line three\"", StringComparison.Ordinal)
            && b7TableStreamVis.Contains("body", StringComparison.Ordinal),
            $"B-7 streaming 2-line GFM table interrupts multi-line title and preserves Line one + table + body (got '{b7TableStreamVis}')");

        string b7SinglePipeDoc = "[read][id]\n\n[id]: https://example.org\n\"Line one\na | b\nLine three\"\n这行必须保留\n";
        var b7SinglePipeFinal = md.Parse(b7SinglePipeDoc, isStreaming: false, configKey: "assistant");
        Check(b7SinglePipeFinal.UsedReferenceFallback
            && !RenderVisibleMarkdownText(b7SinglePipeFinal, false).Contains("a | b", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7SinglePipeFinal, false).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 ordinary single-line pipe text 'a | b' without delimiter row does NOT interrupt multi-line title");
        var b7SinglePipeStream = md.Parse(b7SinglePipeDoc, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: b7SinglePipeDoc);
        Check(b7SinglePipeStream.UsedReferenceFallback
            && !RenderVisibleMarkdownText(b7SinglePipeStream, true).Contains("a | b", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7SinglePipeStream, true).Contains("这行必须保留", StringComparison.Ordinal),
            "B-7 streaming ordinary single-line pipe text 'a | b' without delimiter row does NOT interrupt multi-line title");

        string b7NoOuterPipeTableDoc = "[read][id]\n\n[id]: https://example.org\n\"Line one\na | b\n--- | ---\nLine three\"\nbody\n";
        var b7NoOuterPipeTable = md.Parse(b7NoOuterPipeTableDoc, isStreaming: false, configKey: "assistant");
        Check(b7NoOuterPipeTable.UsedReferenceFallback
            && b7NoOuterPipeTable.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.TableRow)
            && RenderVisibleMarkdownText(b7NoOuterPipeTable, false).Contains("a | b", StringComparison.Ordinal)
            && RenderVisibleMarkdownText(b7NoOuterPipeTable, false).Contains("body", StringComparison.Ordinal),
            "B-7 headerless-outer-pipe GFM table ('a | b\\n--- | ---') interrupts multi-line title and preserves table + body");

        var b7CrossLineLabelSetext = md.Parse("[chapter\n===\nnotes]: https://example.org\nbody", isStreaming: false, configKey: "assistant");
        Check(!b7CrossLineLabelSetext.UsedReferenceFallback
            && b7CrossLineLabelSetext.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.Heading)
            && RenderVisibleMarkdownText(b7CrossLineLabelSetext, false).Contains("body", StringComparison.Ordinal),
            "B-7 Setext underline interrupts cross-line ref-def label and preserves heading + body");

        // B-7 Spot 1: Candidate first line of next-line title MUST NOT swallow a 2-line GFM table header
        // (both single-line quoted `"a | b"` and multi-line `"a | b\n--- | ---\nx | y"`), in finalized AND streaming states!
        foreach (string quotedTableDoc in new[]
        {
            "[read][id]\n\n[id]: https://example.org\n\"a | b\"\n--- | ---\nx | y\n",
            "[read][id]\n\n[id]: https://example.org\n\"a | b\n--- | ---\nx | y\"\n",
        })
        {
            var finQTable = md.Parse(quotedTableDoc, isStreaming: false, configKey: "assistant");
            string finQVis = RenderVisibleMarkdownText(finQTable, false);
            Check(finQTable.UsedReferenceFallback
                && finQTable.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
                && finQTable.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.TableRow)
                && finQVis.Contains("a | b", StringComparison.Ordinal)
                && finQVis.Contains("x | y", StringComparison.Ordinal),
                $"B-7 finalized quoted GFM table header is NOT swallowed as next-line ref-def title (got '{finQVis}')");

            var strQTable = md.Parse(quotedTableDoc, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: quotedTableDoc);
            string strQVis = RenderVisibleMarkdownText(strQTable, true);
            Check(strQTable.UsedReferenceFallback
                && strQTable.TailBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org"))
                && strQTable.TailBlocks.Any(b => b.Kind == MarkdownBlockKind.TableRow)
                && strQVis.Contains("a | b", StringComparison.Ordinal)
                && strQVis.Contains("x | y", StringComparison.Ordinal),
                $"B-7 streaming quoted GFM table header is NOT swallowed as next-line ref-def title (got '{strQVis}')");
        }

        // B-7 Spot 2: Setext headings (=== / ---) and GFM tables close inParagraph in ref-def scanner so a following [id]: resolves!
        foreach (string afterBlockDoc in new[]
        {
            "[read][id]\n\nTitle\n===\n[id]: https://example.org\n",
            "[read][id]\n\nTitle\n---\n[id]: https://example.org\n",
            "[read][id]\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n[id]: https://example.org\n",
        })
        {
            var finAfter = md.Parse(afterBlockDoc, isStreaming: false, configKey: "assistant");
            Check(finAfter.UsedReferenceFallback
                && finAfter.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Text == "read" && i.Target == "https://example.org")),
                $"B-7 finalized Setext/GFM-table closes paragraph so following [id]: resolves ({afterBlockDoc.Replace("\n", "\\n")})");

            var strAfter = md.Parse(afterBlockDoc, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: afterBlockDoc);
            Check(strAfter.UsedReferenceFallback
                && strAfter.TailBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Text == "read" && i.Target == "https://example.org")),
                $"B-7 streaming Setext/GFM-table closes paragraph so following [id]: resolves ({afterBlockDoc.Replace("\n", "\\n")})");
        }

        // B-7 Table continuation MUST stop before fenced code with '|' in info string, ATX heading '# a | b', and blockquote '> a | b'!
        foreach (string fenceInfo in new[] { "~~~lang|demo", "```lang|demo" })
        {
            string closeFence = fenceInfo.StartsWith('~') ? "~~~" : "```";
            string tableThenFence = $"[read][id]\n\na | b\n--- | ---\n{fenceInfo}\n[id]: https://example.org\n{closeFence}\n";
            var finTf = md.Parse(tableThenFence, isStreaming: false, configKey: "assistant");
            Check(!finTf.UsedReferenceFallback
                && finTf.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.TableRow)
                && finTf.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.CodeFence && b.CodeBody.Contains("[id]: https://example.org", StringComparison.Ordinal)),
                $"B-7 finalized table stops before {fenceInfo} so [id] inside fence is NOT registered");

            var strTf = md.Parse(tableThenFence, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: tableThenFence);
            Check(!strTf.UsedReferenceFallback
                && strTf.StableBlocks.Concat(strTf.TailBlocks).Any(b => b.Kind == MarkdownBlockKind.CodeFence && b.CodeBody.Contains("[id]: https://example.org", StringComparison.Ordinal)),
                $"B-7 streaming table stops before {fenceInfo} so [id] inside fence is NOT registered");
        }

        var tableThenHeading = md.Parse("a | b\n--- | ---\n# a | b\n", isStreaming: false, configKey: "assistant");
        Check(tableThenHeading.StableBlocks.Count == 2
            && tableThenHeading.StableBlocks[0].Kind == MarkdownBlockKind.TableRow
            && tableThenHeading.StableBlocks[1].Kind == MarkdownBlockKind.Heading,
            "B-7 table stops before ATX heading '# a | b'");

        var tableThenQuote = md.Parse("a | b\n--- | ---\n> a | b\n", isStreaming: false, configKey: "assistant");
        Check(tableThenQuote.StableBlocks.Count == 2
            && tableThenQuote.StableBlocks[0].Kind == MarkdownBlockKind.TableRow
            && tableThenQuote.StableBlocks[1].Kind == MarkdownBlockKind.BlockQuote,
            "B-7 table stops before blockquote '> a | b'");

        // B-7 Table delimiter rows starting with "- | -" or "- | :-" MUST NOT be mistaken for interrupting list items!
        foreach (string dashDelimTable in new[]
        {
            "a | b\n- | -\nx | y\n",
            "a | b\n- | :-\nx | y\n",
            "| a | b |\n- | -\nx | y\n",
        })
        {
            var finDashTbl = md.Parse(dashDelimTable, isStreaming: false, configKey: "assistant");
            Check(finDashTbl.StableBlocks.Count == 1
                && finDashTbl.StableBlocks[0].Kind == MarkdownBlockKind.TableRow
                && finDashTbl.StableBlocks[0].RawText == dashDelimTable,
                $"B-7 finalized table with single-dash delimiter stays 1 TableRow block ({dashDelimTable.Replace("\n", "\\n")})");
            var strDashTbl = md.Parse(dashDelimTable, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: dashDelimTable);
            Check(strDashTbl.TailBlocks.Count == 1
                && strDashTbl.TailBlocks[0].Kind == MarkdownBlockKind.TableRow
                && strDashTbl.TailBlocks[0].RawText == dashDelimTable,
                $"B-7 streaming table with single-dash delimiter stays 1 TableRow block ({dashDelimTable.Replace("\n", "\\n")})");
        }
        var dashDelimThenRef = md.Parse("[read][id]\n\na | b\n- | -\nx | y\n[id]: https://example.org\n", isStreaming: false, configKey: "assistant");
        Check(dashDelimThenRef.UsedReferenceFallback
            && dashDelimThenRef.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.TableRow && b.RawText.Contains("- | -", StringComparison.Ordinal) && b.RawText.Contains("x | y", StringComparison.Ordinal))
            && dashDelimThenRef.StableBlocks.Any(b => b.Inlines.Any(i => i.Kind == MarkdownInlineKind.Link && i.Target == "https://example.org")),
            "B-7 single-dash table delimiter '- | -' keeps table intact AND resolves following [id]: ref-def");

        // B-8: Monotonic StablePrefix during streaming — never prematurely freeze an extensible table, list, blockquote, or paragraph!
        //      ALSO verifies B-9 streaming->finalized promotion equivalence at EVERY single character prefix!
        foreach (string monoDoc in new[]
        {
            "a | b\n--- | ---\nx | y\n\nnext\n",
            "a | b\n--- | ---\nx\nnext\n",
            "a | b\n- | -\nx | y\n\nnext\n",
            "a | b\n- |\u00a0-\nx | y\n\nnext\n",
            "a | b\n- | -\u00a0\n\nnext\n",
            "a | b\n- | -x\n\nnext\n",
            "| a | b |\n| --- | --- |\n| x | y |\n\nnext\n",
            "| a | b |\n| --- | --- |\nx\nnext\n",
            "| a | b |\n- | :-\nx | y\n\nnext\n",
            "| a | b |\n- |\u3000:-\nx | y\n\nnext\n",
            "| a | b |\n- | -x\n\nnext\n",
            "a | b | c\n- | - | -\nx | y | z\n\nnext\n",
            "| a | b | c |\n- | :- | -:\nx | y | z\n\nnext\n",
            "\u00a0| a | b |\n- | - | -\nx | y | z\n\nnext\n",
            "Paragraph 1\na | b\n- | -\nx | y\n\nnext\n",
            "Paragraph 1\n| a | b |\n- | :-\nx | y\n\nnext\n",
            "- a | b\n- | -\n\nnext\n",
            "> a | b\n--- | ---\n\nnext\n",
            "- item\n\n  more\n\nnext\n",
            "> quote\n  > more\n\nnext\n",
            "Hello\n#x\n\nnext\n",
            "Hello\n\u00a0\n\nnext\n",
            "Hello\n\u3000\n\nnext\n",
            "Paragraph 1\na | b\n--- | ---x\n\nnext\n",
            "Paragraph 1\na | b\n--- | ---\nx | y\n\nnext\n",
            "intro\n- - -\n\nnext\n",
            "intro\n- -\u00a0-\n\nnext\n",
            "intro\n* * *\n\nnext\n",
            "intro\n* *\u3000*\n\nnext\n",
            "intro\n- \u00a0\n\nnext\n",
            "intro\n- \u3000\n\nnext\n",
            "intro\n- - a\n\nnext\n",
            "a | b\n--- | ---\n- - -\n\nnext\n",
            "a | b\n--- | ---\n* * *\n\nnext\n",
            "- item\n- - -\n\nnext\n",
            "- item\n* * *\n\nnext\n",
            "- item\n- - a\n\nnext\n",
        })
        {
            var monoMd = new IncrementalMarkdownEngine();
            IncrementalMarkdownResult? prevMono = null;
            string prevStablePrefix = "";
            int prevStableCount = 0;
            for (int len = 1; len <= monoDoc.Length; len++)
            {
                string prefix = monoDoc[..len];
                prevMono = monoMd.Parse(prefix, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: prefix, previousResult: prevMono);
                Check(prevMono.StablePrefix + prevMono.OpenTail == prefix,
                    $"B-8 exact stablePrefix+openTail invariant on '{monoDoc.Replace("\n", "\\n")}' len={len}");
                Check(prevMono.StablePrefix.StartsWith(prevStablePrefix, StringComparison.Ordinal)
                    && prevMono.StableBlocks.Count >= prevStableCount,
                    $"B-8 StablePrefix MUST be monotonic (retracted at len={len} of '{monoDoc.Replace("\n", "\\n")}': '{prevStablePrefix.Replace("\n", "\\n")}' -> '{prevMono.StablePrefix.Replace("\n", "\\n")}')");
                prevStablePrefix = prevMono.StablePrefix;
                prevStableCount = prevMono.StableBlocks.Count;

                // B-9 equivalence check at every prefix: promoting streaming result -> finalized MUST match fresh Parse(prefix, false)!
                var promAtPrefix = new IncrementalMarkdownEngine().Parse(prefix, isStreaming: false, configKey: "assistant", previousResult: prevMono);
                var freshAtPrefix = new IncrementalMarkdownEngine().Parse(prefix, isStreaming: false, configKey: "assistant");
                Check(promAtPrefix.UsedReferenceFallback == freshAtPrefix.UsedReferenceFallback
                    && promAtPrefix.StableBlocks.Count == freshAtPrefix.StableBlocks.Count
                    && promAtPrefix.TailBlocks.Count == freshAtPrefix.TailBlocks.Count,
                    $"B-9 prefix promotion block count matches fresh Parse(false) at len={len} of '{monoDoc.Replace("\n", "\\n")}'");
                for (int bi = 0; bi < freshAtPrefix.StableBlocks.Count; bi++)
                {
                    Check(promAtPrefix.StableBlocks[bi].Kind == freshAtPrefix.StableBlocks[bi].Kind
                        && promAtPrefix.StableBlocks[bi].HeadingLevel == freshAtPrefix.StableBlocks[bi].HeadingLevel
                        && promAtPrefix.StableBlocks[bi].RawText == freshAtPrefix.StableBlocks[bi].RawText,
                        $"B-9 prefix promotion block[{bi}] matches fresh Parse(false) at len={len} of '{monoDoc.Replace("\n", "\\n")}'");
                }
            }
            // Verify once closed by "\n\nnext\n", the leading block DID freeze into StablePrefix!
            Check(prevStableCount >= 1 && prevStablePrefix.Length > 0,
                $"B-8 leading block freezes cleanly once terminated ('{monoDoc.Replace("\n", "\\n")}')");
        }

        // B-9: Streaming->finalized direct promotion MUST match fresh Parse(s, false) identically across EVERY
        //      streaming-conditional construct (bare ATX #..######, ambiguous HR "- - "/"* * ", partial GFM table delimiters, unterminated HR/Setext/fence/table/ref-def)!
        foreach (string equivDoc in new[]
        {
            "intro\n#",
            "intro\n##",
            "intro\n######",
            "#",
            "###",
            "intro\n- - ",
            "intro\n* * ",
            "intro\n---",
            "intro\n===",
            "intro\n ",
            "- item\n---",
            "- item\n- - ",
            "- item\n```",
            "- item\n#",
            "Paragraph 1\na | b\n--- | ---",
            "Paragraph 1\na | b\n- | -",
            "a | b\n--- | ---",
            "a | b\n- | ",
            "a | b\n- | -\nx | y\n\nnext\n",
            "a | b\n- |\u00a0-\nx | y\n\nnext\n",
            "| a | b |\n- | ",
            "| a | b |\n- | :-\nx | y\n\nnext\n",
            "| a | b |\n- |\u3000:-\nx | y\n\nnext\n",
            "intro\n- \u00a0",
            "intro\n- \u3000",
            "a | b | c\n- | -",
            "a | b | c\n- | - | -\nx | y | z\n\nnext\n",
            "[read][id]\n\n[id]: https://example.org",
            "[read][id]\n\n[id]: reads\n",
        })
        {
            var promMd = new IncrementalMarkdownEngine();
            var strRes = promMd.Parse(equivDoc, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: equivDoc);
            var promRes = promMd.Parse(equivDoc, isStreaming: false, configKey: "assistant", previousResult: strRes);
            var freshRes = new IncrementalMarkdownEngine().Parse(equivDoc, isStreaming: false, configKey: "assistant");

            Check(promRes.UsedReferenceFallback == freshRes.UsedReferenceFallback
                && promRes.StableBlocks.Count == freshRes.StableBlocks.Count
                && promRes.TailBlocks.Count == freshRes.TailBlocks.Count,
                $"B-9 promoted finalized result matches fresh Parse(false) block counts on '{equivDoc.Replace("\n", "\\n")}' (prom={promRes.StableBlocks.Count}, fresh={freshRes.StableBlocks.Count})");
            for (int bi = 0; bi < freshRes.StableBlocks.Count; bi++)
            {
                Check(promRes.StableBlocks[bi].Kind == freshRes.StableBlocks[bi].Kind
                    && promRes.StableBlocks[bi].HeadingLevel == freshRes.StableBlocks[bi].HeadingLevel
                    && promRes.StableBlocks[bi].RawText == freshRes.StableBlocks[bi].RawText,
                    $"B-9 promoted block[{bi}] matches fresh Parse(false) on '{equivDoc.Replace("\n", "\\n")}'");
            }
        }

        // Genuine non-empty "1. item" and "- item" DO interrupt multi-line titles in both finalized and streaming states!
        foreach (string realListLine in new[] { "1. real item", "- real item" })
        {
            string docText = $"[read][id]\n\n[id]: https://example.org\n\"开始\n{realListLine}\n结束\"\n";
            var finInt = md.Parse(docText, isStreaming: false, configKey: "assistant");
            Check(finInt.UsedReferenceFallback
                && finInt.StableBlocks.Any(b => b.Kind == MarkdownBlockKind.ListItem)
                && RenderVisibleMarkdownText(finInt, false).Contains("real item", StringComparison.Ordinal)
                && RenderVisibleMarkdownText(finInt, false).Contains("结束\"", StringComparison.Ordinal),
                $"B-7 finalized non-empty '{realListLine}' interrupts multi-line title and preserves list + body");
            var strInt = md.Parse(docText, isStreaming: true, configKey: "assistant", fullAuthoritativeSource: docText);
            Check(strInt.UsedReferenceFallback
                && strInt.TailBlocks.Any(b => b.Kind == MarkdownBlockKind.ListItem)
                && RenderVisibleMarkdownText(strInt, true).Contains("real item", StringComparison.Ordinal)
                && RenderVisibleMarkdownText(strInt, true).Contains("结束\"", StringComparison.Ordinal),
                $"B-7 streaming non-empty '{realListLine}' interrupts multi-line title and preserves list + body");
        }

        // Paragraph followed by "2. still paragraph" does NOT start a list item or allow [id]: interruption!
        var paraOrdered2 = md.Parse("First paragraph line\n2. still same paragraph\n[id]: https://example.org", isStreaming: false, configKey: "assistant");
        Check(!paraOrdered2.UsedReferenceFallback && paraOrdered2.StableBlocks.Count == 1 && paraOrdered2.StableBlocks[0].Kind == MarkdownBlockKind.Paragraph,
            "B-7 CommonMark §5.2 '2. ...' cannot interrupt a paragraph or allow a following ref-def to interrupt");

        // N-1: Safe Markdown link policy allows http/https clickable URIs and neutralizes non-allowed schemes cleanly
        var httpsLink = MarkdownLinkPolicy.Classify("Kite Spec", "https://kite.invalid/spec");
        Check(httpsLink.SafeHttpUri == "https://kite.invalid/spec" && httpsLink.DisplayText == "Kite Spec", "N-1 https link allowed");
        var httpLink = MarkdownLinkPolicy.Classify("Local", "http://localhost:8080/docs");
        Check(httpLink.SafeHttpUri == "http://localhost:8080/docs" && httpLink.DisplayText == "Local", "N-1 http link allowed");
        var jsLink = MarkdownLinkPolicy.Classify("Click", "javascript:alert(1)");
        Check(jsLink.SafeHttpUri is null && jsLink.DisplayText == "Click (javascript:alert(1))", "N-1 javascript: link blocked with readable target fallback");
        var jsStreamingLink = MarkdownLinkPolicy.Classify("Click", "javascript:alert(1)", isStreaming: true);
        Check(jsStreamingLink.SafeHttpUri is null && jsStreamingLink.DisplayText == "Click", "N-1/B-1 streaming non-HTTP link keeps label length stable");
        var fileLink = MarkdownLinkPolicy.Classify("Secret", "file:///C:/Windows/win.ini");
        Check(fileLink.SafeHttpUri is null && fileLink.DisplayText == "Secret (file:///C:/Windows/win.ini)", "N-1 file: link blocked with readable target fallback");
        var relLink = MarkdownLinkPolicy.Classify("Guide", "docs/spec.md");
        Check(relLink.SafeHttpUri is null && relLink.DisplayText == "Guide (docs/spec.md)", "N-1 relative link non-clickable with readable target fallback");
    }
}

Console.WriteLine("PASS: conversation delta transactions, target isolation, viewport geometry, unified inbox (pending+history), desktop handoff, control room, worktrees, workflow, session handoff, slash skills, session row budget, multi-host cue, avatar unread badges & contrast, header/More menu taxonomy, turn rail geometry, find engine, async find controller, load-older intent lifecycle, async find concurrency (B-8), lazy tool detail loading, global instructions folding, hover preview state machine, acceptance fixtures, §5.8 viewport follow F1–F9 & §5.7 strict single-grapheme streaming S1–S6");

sealed class SingleThreadSyncContext : SynchronizationContext, IDisposable
{
    private readonly System.Collections.Concurrent.BlockingCollection<(SendOrPostCallback Callback, object? State)> queue = new();
    private readonly Thread thread;

    public int ThreadId => thread.ManagedThreadId;

    public SingleThreadSyncContext()
    {
        thread = new Thread(Pump) { IsBackground = true, Name = "KiteTestUiThread" };
        thread.Start();
    }

    private void Pump()
    {
        SetSynchronizationContext(this);
        foreach (var (cb, st) in queue.GetConsumingEnumerable())
        {
            cb(st);
        }
    }

    public override void Post(SendOrPostCallback d, object? state) => queue.Add((d, state));

    public Task RunAsync(Func<Task> action)
    {
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Post(async _ =>
        {
            try
            {
                await action();
                tcs.TrySetResult();
            }
            catch (Exception ex)
            {
                tcs.TrySetException(ex);
            }
        }, null);
        return tcs.Task;
    }

    public void Dispose()
    {
        queue.CompleteAdding();
        thread.Join(2000);
        queue.Dispose();
    }
}
