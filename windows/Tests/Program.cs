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

Console.WriteLine("PASS: conversation delta transactions, target isolation, viewport geometry, unified inbox, desktop handoff");
