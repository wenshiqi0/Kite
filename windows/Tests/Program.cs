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

Console.WriteLine("PASS: conversation delta transactions, target isolation, viewport geometry, unified inbox (pending+history), desktop handoff, control room, worktrees, workflow, session handoff, slash skills, session row budget, multi-host cue, avatar unread badges & contrast, header/More menu taxonomy, turn rail geometry, find engine, async find controller, load-older intent lifecycle, async find concurrency (B-8), lazy tool detail loading, global instructions folding, hover preview state machine & acceptance fixtures");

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
