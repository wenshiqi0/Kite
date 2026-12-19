"""Exercise real Git deltas and isolate the read-only GitHub boundary."""

from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_review_plan as review  # noqa: E402


class ReviewPlanTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        env = patch.dict(os.environ)
        env.start()
        self.addCleanup(env.stop)
        for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"):
            os.environ.pop(key, None)
        os.chdir(tmp.name)
        review.git("init", "-q")
        review.git("config", "user.name", "Test")
        review.git("config", "user.email", "test@example.org")
        review.git("config", "commit.gpgsign", "false")
        review.git("config", "core.hooksPath", "/dev/null")
        self.base = self.commit("a")
        self.first = self.commit("b")
        self.pr = {
            "state": "open",
            "draft": False,
            "user": {"login": "author"},
            "base": {"sha": self.base},
            "head": {"repo": {"full_name": review.REPO}, "sha": self.first},
        }

    def commit(self, text, path="file"):
        Path(path).write_text(text + "\n")
        review.git("add", path)
        review.git("commit", "-qm", text)
        return review.git("rev-parse", "HEAD")

    def marker(self, number=1, verdict="BLOCKED", head=None, *, user=None, association="OWNER"):
        return {
            "user": user or {"login": "author", "type": "User"},
            "author_association": association,
            "body": f"PR-REVIEW: ROUND {number} BASE {self.base} HEAD {head or self.first} {verdict}",
        }

    def plan(self, *entries, comments=(), risk=False):
        return review.plan(self.pr, list(entries), list(comments), high_risk=risk)

    def assert_astra_medium(self, decision):
        self.assertEqual(("gpt-6.3-astra", "medium"), (decision["model"], decision["effort"]))
        self.assertNotIn("platform", decision)

    def test_only_open_ready_current_head(self):
        for fields in (
            {"draft": True},
            {"state": "closed"},
            {"mergeable": False},
            {"mergeable_state": "dirty"},
            {"head": {"repo": None, "sha": self.first}},
            {"head": {"repo": {"full_name": "other/fork"}, "sha": self.first}},
        ):
            with self.subTest(fields=fields), patch.dict(self.pr, fields):
                self.assertEqual("wait", self.plan()["action"])
        self.commit("unpushed")
        self.assertEqual("wait", self.plan()["action"])

    def test_current_head_never_restarts(self):
        for verdict in ("BLOCKED", "PASS"):
            self.assertEqual("stop", self.plan(comments=[self.marker(verdict=verdict)])["action"])
        approval = {
            "user": {"login": "bob", "type": "User"},
            "author_association": "COLLABORATOR",
            "commit_id": self.first,
            "state": "APPROVED",
        }
        self.assertEqual("stop", self.plan(approval)["action"])
        change = {**approval, "user": {"login": "eve", "type": "User"}, "state": "CHANGES_REQUESTED"}
        self.assertEqual("wait", self.plan(approval, change, self.marker(verdict="PASS"))["action"])

    def test_untrusted_comments_and_reviews_ignored_in_public_repo(self):
        spoof_comment = self.marker(
            number=99,
            verdict="PASS",
            user={"login": "mallory", "type": "User"},
            association="NONE",
        )
        spoof_approval = {
            "user": {"login": "mallory", "type": "User"},
            "author_association": "CONTRIBUTOR",
            "commit_id": self.first,
            "state": "APPROVED",
        }
        spoof_changes = {
            "user": {"login": "mallory", "type": "User"},
            "author_association": "NONE",
            "commit_id": self.first,
            "state": "CHANGES_REQUESTED",
        }
        missing_assoc = {"user": {"login": "bob", "type": "User"}, "body": spoof_comment["body"]}
        r = self.plan(spoof_approval, spoof_changes, comments=[spoof_comment, missing_assoc])
        self.assertEqual(("preview", "full", 1), (r["action"], r["scope"], r["round"]))
        self.assert_astra_medium(r)

    def test_invalid_round_zero_pauses(self):
        r = self.plan(comments=[self.marker(number=0, verdict="PASS")])
        self.assertEqual("pause", r["action"])

    def test_initial_delta_and_high_risk_reviews_use_astra_medium(self):
        r = self.plan()
        self.assertEqual(("full", 1), (r["scope"], r["round"]))
        self.assert_astra_medium(r)
        self.pr["head"]["sha"] = self.commit("c")
        for risk in (False, True):
            r = self.plan(self.marker(), risk=risk)
            self.assertEqual(("delta", 2, risk), (r["scope"], r["round"], r["high_risk"]))
            self.assert_astra_medium(r)

    def test_full_review_is_the_pr_diff_from_its_merge_base(self):
        review.git("checkout", "-q", "--detach", self.base)
        self.pr["base"]["sha"] = self.commit("base-only", "unrelated")
        review.git("checkout", "-q", "--detach", self.first)
        self.pr["head"]["sha"] = self.commit("change another file", "another")
        r = self.plan()
        self.assertEqual(("full", self.base, self.pr["head"]["sha"]), (r["scope"], r["base"], r["head"]))
        self.assertEqual(["another", "file"], review.git("diff", "--name-only", r["base"], r["head"]).splitlines())

    def test_equivalent_after_upstream_move_requires_verification_even_after_two(self):
        review.git("checkout", "-q", "--detach", self.base)
        self.pr["base"]["sha"] = self.commit("new upstream", "other")
        self.pr["head"]["sha"] = self.commit("b")
        self.assertEqual("verify", self.plan(self.marker(2, "PASS"))["action"])
        self.assertEqual("wait", self.plan(self.marker(1, "BLOCKED"))["action"])
        self.pr["head"]["sha"] = self.commit("c")
        r = self.plan(self.marker())
        self.assertEqual("range-diff", r["scope"])
        self.assert_astra_medium(r)

    def test_limit_across_heads_uses_reviews_and_comments_in_numeric_order(self):
        self.pr["head"]["sha"] = self.commit("more")
        for n in (2, 10):
            r = self.plan(self.marker(), comments=[self.marker(n, head=self.first)])
            self.assertEqual(("pause", n), (r["action"], r["round"]))

    def test_short_sha_and_non_final_fenced_markers_ignored_by_plan(self):
        short_marker = self.marker(number=2, verdict="PASS", head=self.first[:7])
        fenced_marker = {
            "user": {"login": "author", "type": "User"},
            "author_association": "OWNER",
            "body": f"示例\n```text\nPR-REVIEW: ROUND 2 BASE {self.base} HEAD {self.first} PASS\n```\n不要合并",
        }
        trailing_marker = {
            "user": {"login": "author", "type": "User"},
            "author_association": "OWNER",
            "body": f"PR-REVIEW: ROUND 2 BASE {self.base} HEAD {self.first} PASS\n补充说明",
        }
        r = self.plan(comments=[short_marker, fenced_marker, trailing_marker])
        self.assertEqual(("preview", "full", 1), (r["action"], r["scope"], r["round"]))
        self.assert_astra_medium(r)

        crlf_trailing_blank = {
            "user": {"login": "author", "type": "User"},
            "author_association": "OWNER",
            "body": f"LGTM\r\n\r\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS\r\n  \r\n",
        }
        self.assertEqual("stop", self.plan(comments=[crlf_trailing_blank])["action"])

    def test_list_and_blockquote_fenced_markers_recognized_by_plan(self):
        self.pr["head"]["sha"] = self.commit("fix")
        pass_r1 = self.marker(number=1, verdict="PASS", head=self.first)
        for body in (
            f"- ```text\n  log\n  ```\n\nPR-REVIEW: ROUND 2 BASE {self.base} HEAD {self.first} BLOCKED",
            f"1. ~~~text\n   log\n   ~~~\n\nPR-REVIEW: ROUND 2 BASE {self.base} HEAD {self.first} BLOCKED",
            f"> ```text\n> log\n> ```\n\nPR-REVIEW: ROUND 2 BASE {self.base} HEAD {self.first} BLOCKED",
        ):
            with self.subTest(body=body):
                blocked_r2 = {
                    "user": {"login": "author", "type": "User"},
                    "author_association": "OWNER",
                    "body": body,
                    "created_at": "2026-12-19T08:10:00Z",
                }
                r = self.plan(comments=[pass_r1, blocked_r2])
                self.assertEqual(("pause", 2), (r["action"], r["round"]))

    def test_paragraph_ordered_list_boundary_in_plan(self):
        # Unclosed top-level fences or unclosed outer HTML containers across paragraphs
        # MUST NOT mark current head reviewed.
        for body in (
            f"review\n2. example\n   ~~~\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"review\n\u0661. example\n   ~~~\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f'<img src="x">\n~~~\n\n~~~\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f"<details>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<details>\n<summary>Logs</summary>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<code>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<div>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<span>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"hi <code>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<ruby>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<select><option>a\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<menu><li>a\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<table><caption>Cap\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f'<object data="a">\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f"<template>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f'<body style="display:none">\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f'<html style="display:none">\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f"<body hidden>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<html hidden>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<frameset>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<frameset></frameset>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f'<body lang="en">ok</body>\n<body style="display:none">\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f"Findings above.\n\n<body>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f'hi <body style="display:none">\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f'<body style="display:none"><template></body></template>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            *(
                f"<body hidden><{tag}></body></{tag}>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS"
                for tag in ("table", "object", "applet", "marquee", "select")
            ),
            *(
                f"<html hidden><{tag}></html></{tag}>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS"
                for tag in ("table", "object", "applet", "marquee", "select")
            ),
            f"<body hidden><table><td></body></td></table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<body hidden><table><caption></body></caption></table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<body hidden><svg><foreignObject></body></foreignObject></svg>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<body hidden><math><mtext></body></mtext></math>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<table><body hidden></table><table></body></table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f'<body hidden><table><body lang="en">x</body></body></table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f'<div style="display:none">\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f'<span style="display:none">\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS',
            f"hi <p>\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<p>PR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS</p>\n</body><!--\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<p>PR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS</p>\n</html><!--\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            f"<span>PR-</span>REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS",
            *(
                f"<{tag}>\n\nx</{tag}>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} PASS"
                for tag in ("span", "ruby", "mark", "sub", "sup", "time", "abbr", "q", "samp")
            ),
        ):
            with self.subTest(rejected=body):
                swallowed_pass = {
                    "user": {"login": "author", "type": "User"},
                    "author_association": "OWNER",
                    "body": body,
                }
                r = self.plan(comments=[swallowed_pass])
                self.assertEqual(("preview", "full", 1), (r["action"], r["scope"], r["round"]))

        # Closed top-level fence, closed HTML containers (incl. WHATWG optional end tags), or HTML
        # type-7 void block followed by blank line MUST be recognized as reviewed.
        for body in (
            f"review\n2. example\n   ~~~\nbody\n   ~~~\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f'<img src="x">\n~~~\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f"<details>\n<summary>Logs</summary>\nlog\n</details>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<details><summary>Logs</summary><p>x</details>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<div>x</div>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"hi <code>x</code>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<ul><li>a</ul>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<ruby>字<rt>zi</ruby>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<ruby>字<rp>(<rt>zi<rp>)</ruby>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<select><option>a<option>b</select>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f'<select><optgroup label="g"><option>a<hr><option>b</select>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f"<datalist><option>a<option>b</datalist>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<menu><li>a<li>b</menu>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<table><caption>Cap<tr><td>a</table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"<table><colgroup><col><tr><td>a</table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f'<object data="a">\n<p>fallback</object>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            *(
                f"<{tag}>\n<p>fallback</{tag}>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED"
                for tag in ("applet", "marquee", "template", "button", "center", "dir", "listing")
            ),
            f'<body lang="en">text</body>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<html lang="en">text</html>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'Findings above.\n\n<body lang="en">text</body>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<template><body style="display:none"></template>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            *(
                f'<{tag}><{root} lang="en">x</{root}></{tag}>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED'
                for tag in ("table", "object", "applet", "marquee", "select")
                for root in ("body", "html")
            ),
            f'<table><td><body lang="en">x</body></td></table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<table><th><html lang="en">x</html></th></table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<table><caption><body lang="en">x</body></caption></table>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<svg><foreignObject><body lang="en">x</body></foreignObject></svg>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<svg><title><html lang="en">x</html></title></svg>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<svg><desc><body lang="en">x</body></desc></svg>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<math><mtext><body lang="en">x</body></mtext></math>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<math><mi><html lang="en">x</html></mi></math>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f'<math><annotation-xml encoding="text/html"><body lang="en">x</body></annotation-xml></math>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED',
            f"Findings above.\n\n<frameset></frameset>\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
            f"🚀 Findings\n\nPR-REVIEW: ROUND 1 BASE {self.base} HEAD {self.first} BLOCKED",
        ):
            with self.subTest(accepted=body):
                valid_blocked = {
                    "user": {"login": "author", "type": "User"},
                    "author_association": "OWNER",
                    "body": body,
                }
                self.assertEqual("stop", self.plan(comments=[valid_blocked])["action"])

    def test_missing_revision_does_not_trigger_full_review(self):
        self.pr["head"]["sha"] = self.commit("more")
        with self.assertRaises(subprocess.CalledProcessError):
            self.plan(self.marker(head="a" * 40))

    def test_extra_round_decision_is_not_reusable(self):
        head = self.pr["head"]["sha"] = self.commit("more")
        args = ("--claim", "--approved-round")
        api = (self.pr, [self.marker(2)], [], self.pr)
        for decision in ("3@" + self.first, "4@" + head):
            self.assertEqual("pause", self.cli(*args, decision, api=api)[1]["action"])
        _, r = self.cli(*args, "3@" + head, api=api)
        self.assertEqual("dispatch", r["action"])
        self.assert_astra_medium(r)
        self.assertEqual("pause", self.cli(*args, "3@" + head, api=api)[1]["action"])

    def cli(self, *args, api=()):
        stdout = io.StringIO()
        with patch.object(sys, "argv", ["plan", "7", *args]), contextlib.redirect_stdout(stdout), \
                patch.object(review, "gh_api_json", side_effect=api) as gh:
            code = review.main()
        if not api:
            gh.assert_not_called()
        return code, json.loads(stdout.getvalue())

    def test_preview_claim_shared_across_worktrees_and_record(self):
        api = (self.pr, [], [], self.pr)
        self.assertEqual("preview", self.cli(api=api)[1]["action"])
        self.assertEqual("dispatch", self.cli("--claim", api=api)[1]["action"])
        review.git("worktree", "add", "-q", "--detach", "second", self.first)
        os.chdir("second")
        code, decision = self.cli("--claim", api=api)
        self.assertEqual((2, "pause"), (code, decision["action"]))
        _, result = self.cli("--record", "1", "--uncached-input", "150000", "--cached-input", "700000")
        self.assertTrue(result["warning"])
        self.assertIsNone(result["output"])
        self.assertIsNone(result["actual_model"])
        with self.assertRaises(FileExistsError):
            self.cli("--record", "1")

    def test_changed_pr_during_claim_no_reservation(self):
        for updates in (
            {"draft": True},
            {"mergeable_state": "dirty"},
            {"head": {"repo": {"full_name": review.REPO}, "sha": self.base}},
            {"base": {"sha": self.first}},
        ):
            code, result = self.cli("--claim", api=(self.pr, [], [], {**self.pr, **updates}))
            self.assertEqual((2, "wait"), (code, result["action"]))
        self.assertFalse(Path(".git/kite-pr-review").exists())

    def test_no_claim_for_dirty_worktree(self):
        Path("file").write_text("not in PR")
        _, r = self.cli("--claim", api=(self.pr, [], [], self.pr))
        self.assertEqual("wait", r["action"])
        self.assertFalse(Path(".git/kite-pr-review").exists())

    def test_usage_excludes_cache_and_warns_at_output_threshold(self):
        self.cli("--claim", api=(self.pr, [], [], self.pr))
        _, r = self.cli(
            "--record", "1", "--uncached-input", "149999", "--cached-input", "5000000",
            "--output", "9999", "--actual-model", "gpt-6.3-astra", "--actual-effort", "medium",
        )
        self.assertFalse(r["warning"])
        self.assertFalse(r["selection_differs"])
        self.assertEqual("gpt-6.3-astra", r["actual_model"])
        self.pr["head"]["sha"] = self.commit("update")
        self.cli("--claim", api=(self.pr, [self.marker()], [], self.pr))
        _, r = self.cli(
            "--record", "2", "--output", "10000", "--actual-model", "gpt-6.3-astra-medium",
            "--actual-effort", "medium",
        )
        self.assertTrue(r["warning"])
        self.assertFalse(r["selection_differs"])
        head = self.pr["head"]["sha"] = self.commit("third")
        self.cli("--claim", "--approved-round", "3@" + head, api=(self.pr, [self.marker(2)], [], self.pr))
        _, r = self.cli("--record", "3", "--actual-effort", "high")
        self.assertFalse(r["warning"])
        self.assertTrue(r["selection_differs"])


if __name__ == "__main__":
    unittest.main()
