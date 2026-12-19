#!/usr/bin/env python3
"""Unit tests for scripts/pr_review_gate.py."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_review_gate as gate  # noqa: E402


HEAD = "5aae7f02113bb6e0a4a06e6b9c22fb55958c34c0"
BASE = "fae30bf1aa77dc0c47994cf4bb09a0e5935aafba"
OTHER = "3bd4b4b85a64ef6091a219e5cae8f172532fb370"
OWNER = {"login": "alice", "type": "User"}
REVIEWER = {"login": "bob", "type": "User"}
STRANGER = {"login": "mallory", "type": "User"}
BOT = {"login": "github-actions[bot]", "type": "Bot"}


def trusted_review(
    body: str = "",
    *,
    user: dict = OWNER,
    association: str = "OWNER",
    state: str = "COMMENTED",
    commit_id: str = HEAD,
    submitted_at: str = "2026-12-19T08:00:00Z",
) -> dict:
    return {
        "user": user,
        "author_association": association,
        "state": state,
        "commit_id": commit_id,
        "body": body,
        "submitted_at": submitted_at,
    }


def trusted_comment(
    body: str,
    *,
    user: dict = OWNER,
    association: str = "OWNER",
    created_at: str = "2026-12-19T08:05:00Z",
) -> dict:
    return {
        "user": user,
        "author_association": association,
        "body": body,
        "created_at": created_at,
    }


class PrReviewGateTests(unittest.TestCase):
    def test_missing_review_fails(self) -> None:
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[], comments=[])
        self.assertEqual(state, "failure")
        self.assertIn("Missing PR-REVIEW PASS", desc)

    def test_pass_marker_in_owner_review_succeeds(self) -> None:
        reviews = [trusted_review(f"LGTM\n\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS")]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "success")
        self.assertIn("ROUND 1 PASS", desc)

    def test_pass_marker_with_full_sha_in_comment_succeeds(self) -> None:
        comments = [trusted_comment(f"range-diff equivalent\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS")]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[], comments=comments)
        self.assertEqual(state, "success")
        self.assertIn("ROUND 2 PASS", desc)

    def test_pass_marker_with_uppercase_40char_sha_succeeds(self) -> None:
        comments = [trusted_comment(f"LGTM\n\nPR-REVIEW: ROUND 1 BASE {BASE.upper()} HEAD {HEAD.upper()} PASS\n\n")]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[], comments=comments)
        self.assertEqual(state, "success")
        self.assertIn("ROUND 1 PASS", desc)

    def test_short_sha_markers_are_rejected(self) -> None:
        for body in (
            f"PR-REVIEW: ROUND 1 BASE {BASE[:7]} HEAD {HEAD[:7]} PASS",
            f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD[:7]} PASS",
            f"PR-REVIEW: ROUND 1 BASE {BASE[:7]} HEAD {HEAD} PASS",
            f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD[:39]} PASS",
        ):
            with self.subTest(body=body):
                state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[], comments=[trusted_comment(body)])
                self.assertEqual(state, "failure")

    def test_fenced_example_or_non_final_marker_is_rejected(self) -> None:
        cases = (
            f"示例\n```text\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS\n```\n请勿合并",
            f"示例\n```text\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS\n```",
            f"示例\n```text\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS",
            f"示例\n~~~text\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS",
            f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS\n还有待修复项",
            f"    PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS",
            f"> PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS",
        )
        for body in cases:
            with self.subTest(body=body):
                state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[trusted_review(body)], comments=[])
                self.assertEqual(state, "failure")

    def test_only_final_standalone_marker_counts_when_body_has_earlier_example_or_marker(self) -> None:
        fenced_then_blocked = (
            f"引用示例：\n```text\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS\n```\n\n"
            f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} BLOCKED\r\n\r\n"
        )
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[trusted_review(fenced_then_blocked)], comments=[])
        self.assertEqual(state, "failure")
        self.assertIn("ROUND 1 BLOCKED", desc)

        multiple_markers = (
            f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS\n"
            f"PR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED"
        )
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[trusted_review(multiple_markers)], comments=[])
        self.assertEqual(state, "failure")
        self.assertIn("ROUND 2 BLOCKED", desc)

        inline_backticks_before_pass = (
            f"已检查 ```PR-REVIEW``` 格式。\n\n"
            f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS\r\n   \r\n"
        )
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[trusted_review(inline_backticks_before_pass)], comments=[])
        self.assertEqual(state, "success")
        self.assertIn("ROUND 1 PASS", desc)

    def test_list_and_blockquote_fences_do_not_swallow_following_blocked_or_pass(self) -> None:
        pass_r1 = trusted_comment(
            f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS",
            created_at="2026-12-19T08:00:00Z",
        )
        variants = (
            # Exact B-6 reproducer: bullet list with backtick fence + indented closing fence.
            f"- ```text\n  log\n  ```\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Tilde fence inside bullet list.
            f"* ~~~text\n  log\n  ~~~\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Numbered list item with fence.
            f"1. ```text\n   log\n   ```\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Nested bullet list with fence.
            f"- outer\n  - ```text\n    log\n    ```\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Blockquote with fence (containing example PASS inside).
            f"> ```text\n> PR-REVIEW: ROUND 9 BASE {BASE} HEAD {HEAD} PASS\n> ```\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Nested blockquote + list + tilde fence.
            f"> - item\n>   1. ~~~diff\n>      + line\n>      ~~~\n>\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED",
            # List item with blank line before indented fence.
            f"- Evidence:\n\n  ```text\n  log\n  ```\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED",
            # 4-backtick outer fence inside list wrapping inner 3-backtick example.
            f"- ````markdown\n  ```text\n  PR-REVIEW: ROUND 9 BASE {BASE} HEAD {HEAD} PASS\n  ```\n  ````\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED",
        )
        for body in variants:
            with self.subTest(body=body):
                blocked_r2 = trusted_comment(body, created_at="2026-12-19T08:10:00Z")
                state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[], comments=[pass_r1, blocked_r2])
                self.assertEqual(state, "failure")
                self.assertIn("ROUND 2 BLOCKED", desc)

        # Unclosed top-level fence after a preceding list item MUST still reject the marker.
        top_level_unclosed_after_list = (
            f"- item 1\n\n```text\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS"
        )
        state, _ = gate.evaluate_gate(
            head_sha=HEAD,
            pr_author="alice",
            reviews=[trusted_review(top_level_unclosed_after_list)],
            comments=[],
        )
        self.assertEqual(state, "failure")

        # Indented/quoted marker inside an unclosed list or blockquote fence MUST still be rejected.
        for nested_marker in (
            f"- ```text\n  PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS",
            f"> ```text\n> PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS",
        ):
            with self.subTest(nested_marker=nested_marker):
                state, _ = gate.evaluate_gate(
                    head_sha=HEAD,
                    pr_author="alice",
                    reviews=[trusted_review(nested_marker)],
                    comments=[],
                )
                self.assertEqual(state, "failure")

    def test_commonmark_paragraph_vs_list_interruption_and_html_blocks(self) -> None:
        pass_r1 = trusted_comment(
            f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS",
            created_at="2026-12-19T08:00:00Z",
        )
        # Non-1 ordered list markers and empty markers cannot interrupt a paragraph:
        # subsequent 3-space fence is top-level (NOT nested in a list).
        rejected_bodies = (
            # Exact B-6 reproducer #1: unclosed top-level tilde fence swallows PASS.
            f"review\n2. example\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            f"review\n2. example\n   ```text\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            f"review\n0. example\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            f"review\n10. example\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            f"review\n  2. example\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            # Empty list markers cannot interrupt a paragraph (`-` is Setext H2, `*`/`+`/`1.` stay paragraph).
            f"review\n1.\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            f"review\n-\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            f"review\n*\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            f"review\n+\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            # Same-line fence on `2. ~~~text` cannot interrupt paragraph; `   ~~~` opens unclosed top-level fence.
            f"review\n2. ~~~text\n   log\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            # Closing fence with trailing non-space text does not close the fence.
            f"```text\nbody\n``` not-closing\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            # Unclosed opaque HTML blocks (comment / pre) hide or enclose PASS.
            f"<!--\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            f"<pre>\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            # HTML type-7 block (`<img src="x">`) followed by unclosed fence swallows PASS (Round 4 B-6).
            f'<img src="x">\n~~~\n\n~~~\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS',
            # HTML type-6 block (`<p>` or `</details>` without blank line) is NOT a Markdown paragraph.
            f"<p>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"<details>\n<summary>Logs</summary>\n\n```text\nlog\n```\n\n</details>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            # Unicode Arabic-Indic digit `١.` is NOT an ASCII CommonMark ordered list marker (Round 4 B-6).
            f"review\n\u0661. example\n   ~~~\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            # Inline raw HTML wrappers or Markdown inline wrappers enclosing the marker line.
            f'hi <span style="display:none">\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS',
            f'review <span style="display:none" />\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS',
            f"review <code />\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"review <script />\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"review <textarea>x</p><p>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"review <title>x</p><p>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"review <xmp>x</p><p>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"review <code>x</p><p>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"review <plaintext>x\n\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"hi <script>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"hi <code>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"hi <p>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"🚀 hi <p>\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f'hi <p class="x">\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS',
            f"<span>PR-</span>REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            # Round 9 B-13: earlier duplicate `<p>` MUST NOT spoof a final marker swallowed by `</body><!--` / `</html><!--` / `<details>`.
            f"<p>PR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS</p>\n</body><!--\n\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"<p>PR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS</p>\n</html><!--\n\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"PR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS\n\n<details>\n\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"`inline\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS`",
            f"**bold\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS**",
            # Unclosed outer HTML containers / active formatting MUST NOT wrap a valid PASS (B-6, B-10, B-11, B-12, B-13).
            f"<details>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<details>\n<summary>Logs</summary>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<code>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<div>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<div style="display:none">\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f"<span>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<span style="display:none">\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f"hi <code>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<em>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"hi <em>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<a href="x">\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'hi <a href="x">\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f"<ruby>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<select><option>a\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<menu><li>a\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<table><caption>Cap\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<object data="a">\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f"<template>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"intro\n\n<template>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            # Round 10 B-15: unclosed document-level roots (`<body>`/`<html>`) and `<frameset>` MUST be rejected.
            f"<body>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<html>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<body style="display:none">\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'<html style="display:none">\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f"<body hidden>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<html hidden>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<frameset>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<frameset></frameset>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<body lang="en">ok</body>\n<body style="display:none">\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'<body lang="en">ok</body>\n<html hidden>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'<html lang="en"><body>text</body>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            # Unclosed document roots after prose, nested inside closed `<html>`, duplicated, inline, or closed only inside inert `<template>`.
            f"Findings above.\n\n<body>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"Findings above.\n\n<html>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"Findings above.\n\n<frameset>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<html lang="en"><body lang="en">x</body><body style="display:none"></html>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'<html lang="en"><body lang="en">x</body><html style="display:none"></html>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'<html lang="en"><body lang="en">x</body><frameset></html>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'<body lang="en">x<body style="display:none">y</body>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'hi <body style="display:none">\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f'<body style="display:none"><template></body></template>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f"<!DOCTYPE html><frameset></frameset>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<html lang="en"><head></head><frameset></frameset></html>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            # Round 11 B-15: HTML5-ignored `</body>`/`</html>` inside WHATWG scoping boundaries MUST NOT close unclosed `<body>`/`<html>`.
            *(
                f"<body hidden><{tag}></body></{tag}>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS"
                for tag in ("table", "object", "applet", "marquee", "select")
            ),
            *(
                f"<html hidden><{tag}></html></{tag}>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS"
                for tag in ("table", "object", "applet", "marquee", "select")
            ),
            f"<body hidden><table><td></body></td></table>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<body hidden><table><caption></body></caption></table>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<body hidden><svg><foreignObject></body></foreignObject></svg>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<body hidden><math><mtext></body></mtext></math>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            # Round 12 cross-container & outer+inner+stray-close spoofs MUST remain rejected.
            f"<table><body hidden></table><table></body></table>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f"<table><td><body hidden></td><td></body></td></table>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            f'<body hidden><table><body lang="en">x</body></body></table>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS',
            f"Findings above.\n\n<frameset><table></frameset></table>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS",
            # Round 7 B-11: non-formatting inline end tags MUST NOT cross over a special `<p>` across paragraphs.
            *(
                f"<{tag}>\n\nx</{tag}>\n\nPR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS"
                for tag in ("span", "ruby", "mark", "sub", "sup", "time", "abbr", "q", "samp", "my-box")
            ),
            # Non-blank trailing Unicode NBSP / form-feed lines are NOT CommonMark blank lines.
            f"PR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS\n\u00a0",
            f"PR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS\n\x0c",
            # Lazy continuation into blockquote/list or GFM table row is NOT a top-level paragraph.
            f"> quote\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"- item\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            f"| a |\n| - |\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS",
            # Link reference definition title swallowing marker.
            f'[x]: /y "title\nPR-REVIEW: ROUND 4 BASE {BASE} HEAD {HEAD} PASS"',
            # Lazy paragraph continuation inside blockquote followed by top-level fence.
            f"> para\nlazy\n~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
            # Setext heading closes paragraph, followed by unclosed top-level fence.
            f"review\n===\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} PASS",
        )
        for body in rejected_bodies:
            with self.subTest(rejected=body):
                state, _ = gate.evaluate_gate(
                    head_sha=HEAD,
                    pr_author="alice",
                    reviews=[trusted_review(body)],
                    comments=[],
                )
                self.assertEqual(state, "failure")

        # Exact B-6 reproducers (Round 3 + Round 4) and valid closed-fence / non-fence cases MUST recognize BLOCKED over old PASS.
        accepted_blocked_bodies = (
            f"review\n2. example\n   ~~~\nbody\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"review\r\n2. example\r\n   ~~~\r\nbody\r\n   ~~~\r\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED\r\n\r\n",
            f"review\n2. example\n   ```text\nbody\n   ```\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Round 4 B-6 exact reproducer: HTML type-7 `<img src="x">` absorbs `~~~`; blank line ends HTML block.
            f'<img src="x">\n~~~\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            # Non-empty `1.` / `1)` / `-` DO interrupt a paragraph and own their indented fences.
            f"review\n1. example\n   ~~~\n   body\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"review\n1) example\n   ~~~\n   body\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"review\n- item\n  ~~~\n  body\n  ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"review\n1. ~~~text\n   log\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Blank line / ATX heading / thematic break end paragraph so `2.` IS a real list item.
            f"review\n\n2. example\n   ~~~\n   body\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"review\n# Heading\n2. example\n   ~~~\n   body\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"review\n***\n2. example\n   ~~~\n   body\n   ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # 4-space indented `~~~` after paragraph (continuation) or after blank (indented code) is NOT a fence.
            f"review\n    ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"review\n\n    ~~~\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # HTML comment / pre / textarea / details / div / code / list / table (properly closed) before marker.
            f"<!--\n```text\n-->\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<pre>\n```text\n</pre>\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<textarea>\n```text\n</textarea>\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<details>\n<summary>Logs</summary>\n\n```text\nlog\n```\n\n</details>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<details>\n<summary>Logs</summary>\nlog\n</details>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<details><summary>Logs</summary><p>x</details>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<div>x</div>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"hi <code>x</code>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<ul><li>a</ul>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<ul><li><p>a<li>b</ul>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<menu><li>a<li>b</menu>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<dl><dt>k<dd>v</dl>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<dl><div><dt>k<dd>v</div></dl>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<ruby>字<rt>zi</ruby>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<ruby>字<rp>(<rt>zi<rp>)</ruby>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<select><option>a<option>b</select>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f'<select><optgroup label="g"><option>a<hr><option>b</select>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f"<datalist><option>a<option>b</datalist>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<table><tr><td>a<td>b</table>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<table><caption>Cap<tr><td>a</table>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<table><colgroup><col><tr><td>a</table>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<table><colgroup><col><template><col></template><tbody><tr><td>a</table>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<p>intro\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"<p>intro<hr>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Round 8 B-12: WHATWG "in body" end-tag containers implicitly closing `<p>`.
            f'<object data="a">\n<p>fallback</object>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            *(
                f"<{tag}>\n<p>fallback</{tag}>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED"
                for tag in ("applet", "marquee", "template", "button", "center", "dir", "listing")
            ),
            # Round 9 B-14: closed attributed `<body>`/`<html>` prefixes (standalone or after prose/containers) MUST NOT discard following BLOCKED.
            f'<body lang="en">text</body>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'<html lang="en">text</html>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'<html lang="en"><body lang="en">text</body></html>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'Findings above.\n\n<body lang="en">text</body>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'Findings above.\n\n<html lang="en">text</html>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'See <body lang="en">text</body> here.\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'<div><body lang="en">text</body></div>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'<p><body lang="en">text</body></p>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'<svg><foreignObject><body lang="en">x</body></foreignObject></svg>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f'<template><body style="display:none"></template>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            # Round 12 B-14: paired `<body>`/`<html>` completely inside closed scoping boundaries + post-prose closed `<frameset>`.
            *(
                f'<{tag}><{root} lang="en">x</{root}></{tag}>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED'
                for tag in ("table", "object", "applet", "marquee", "select")
                for root in ("body", "html")
            ),
            *(
                f'<table><{cell}><{root} lang="en">x</{root}></{cell}></table>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED'
                for cell in ("td", "th", "caption")
                for root in ("body", "html")
            ),
            *(
                f'<svg><{svg_el}><{root} lang="en">x</{root}></{svg_el}></svg>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED'
                for svg_el in ("foreignObject", "title", "desc")
                for root in ("body", "html")
            ),
            *(
                f'<math><{math_el}><{root} lang="en">x</{root}></{math_el}></math>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED'
                for math_el in ("mtext", "mi", "mo", "mn", "ms")
                for root in ("body", "html")
            ),
            *(
                f'<math><annotation-xml encoding="text/html"><{root} lang="en">x</{root}></annotation-xml></math>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED'
                for root in ("body", "html")
            ),
            f"Findings above.\n\n<frameset></frameset>\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Astral Unicode emoji before marker verifies Python-to-JS provenance nonce slicing.
            f"🚀 Findings listed above\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # CommonMark §2.1 bare CR line ending.
            f"review\rPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Plain math `<`/`>`, closed inline HTML, void `<img />`, autolinks, and hard line breaks before marker.
            f"1 < 2 and 3 > 1\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"hi <span>ok</span>\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f'hi <img src="x" />\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED',
            f"see https://example.com\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"LGTM  \nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            f"LGTM\\\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
            # Tab-indented list fence.
            f"-\t```text\n\tlog\n\t```\n\nPR-REVIEW: ROUND 3 BASE {BASE} HEAD {HEAD} BLOCKED",
        )
        for body in accepted_blocked_bodies:
            with self.subTest(accepted=body):
                blocked_r3 = trusted_comment(body, created_at="2026-12-19T08:10:00Z")
                state, desc = gate.evaluate_gate(
                    head_sha=HEAD,
                    pr_author="alice",
                    reviews=[],
                    comments=[pass_r1, blocked_r3],
                )
                self.assertEqual(state, "failure")
                self.assertIn("ROUND 3 BLOCKED", desc)

    def test_missing_bun_or_parse5_fails_closed_for_candidate_markers_and_skips_non_candidates(self) -> None:
        for env_override in (
            {"KITE_PR_REVIEW_BUN": "/nonexistent/bun-missing"},
            {"KITE_PR_REVIEW_PARSE5": "/nonexistent/parse5-missing.js"},
        ):
            with self.subTest(env=env_override), patch.dict(os.environ, env_override, clear=False):
                # Comments without a raw PR-REVIEW final line never invoke bun or parse5.
                state, _ = gate.evaluate_gate(
                    head_sha=HEAD,
                    pr_author="alice",
                    reviews=[trusted_review("ordinary comment")],
                    comments=[],
                )
                self.assertEqual(state, "failure")
                # A candidate marker MUST fail closed when bun or parse5 is unavailable.
                with self.assertRaises(RuntimeError):
                    gate.evaluate_gate(
                        head_sha=HEAD,
                        pr_author="alice",
                        reviews=[trusted_review(f"LGTM\n\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS")],
                        comments=[],
                    )

    def test_blocked_marker_fails_without_human_approval(self) -> None:
        reviews = [trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} BLOCKED")]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")
        self.assertIn("BLOCKED", desc)

    def test_human_approval_overrides_blocked_marker_for_user_ruling(self) -> None:
        reviews = [
            trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} BLOCKED", submitted_at="2026-12-19T08:00:00Z"),
            trusted_review(user=REVIEWER, association="COLLABORATOR", state="APPROVED", submitted_at="2026-12-19T08:05:00Z"),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "success")
        self.assertIn("@bob", desc)

    def test_dismissed_and_pending_reviews_are_ignored_for_markers(self) -> None:
        reviews = [
            trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS", state="DISMISSED"),
            trusted_review(f"PR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS", state="PENDING", submitted_at="2026-12-19T08:01:00Z"),
        ]
        state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")

    def test_later_round_pass_overrides_earlier_blocked_on_same_head(self) -> None:
        reviews = [
            trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} BLOCKED", submitted_at="2026-12-19T08:00:00Z"),
            trusted_review(f"PR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} PASS", submitted_at="2026-12-19T08:10:00Z"),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "success")
        self.assertIn("ROUND 2 PASS", desc)

    def test_stale_head_pass_does_not_satisfy_new_head(self) -> None:
        reviews = [trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {OTHER} PASS")]
        state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")

    def test_human_non_author_approved_review_on_head_succeeds(self) -> None:
        reviews = [trusted_review(user=REVIEWER, association="MEMBER", state="APPROVED")]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "success")
        self.assertIn("@bob", desc)

    def test_bot_or_self_approval_does_not_satisfy_human_fallback(self) -> None:
        for user, assoc in ((OWNER, "OWNER"), (BOT, "OWNER"), (BOT, "NONE")):
            with self.subTest(user=user, assoc=assoc):
                reviews = [trusted_review(user=user, association=assoc, state="APPROVED")]
                state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
                self.assertEqual(state, "failure")

    def test_human_changes_requested_blocks_fallback(self) -> None:
        reviews = [
            trusted_review(user=REVIEWER, association="COLLABORATOR", state="APPROVED"),
            trusted_review(user=REVIEWER, association="COLLABORATOR", state="CHANGES_REQUESTED"),
        ]
        state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")

    def test_human_changes_requested_blocks_even_with_pass_marker(self) -> None:
        reviews = [
            trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS", submitted_at="2026-12-19T08:00:00Z"),
            trusted_review(user=REVIEWER, association="COLLABORATOR", state="CHANGES_REQUESTED", submitted_at="2026-12-19T08:05:00Z"),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")
        self.assertIn("@bob", desc)

    def test_pass_marker_with_crlf_line_endings_succeeds(self) -> None:
        reviews = [trusted_review(f"LGTM\r\nPR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS\r\n")]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "success")
        self.assertIn("ROUND 1 PASS", desc)

    def test_multi_digit_round_uses_numeric_order(self) -> None:
        reviews = [
            trusted_review(f"PR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED", submitted_at="2026-12-19T08:00:00Z"),
            trusted_review(f"PR-REVIEW: ROUND 10 BASE {BASE} HEAD {HEAD} PASS", submitted_at="2026-12-19T08:10:00Z"),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "success")
        self.assertIn("ROUND 10 PASS", desc)

    def test_later_round_blocked_overrides_earlier_pass_on_same_head(self) -> None:
        reviews = [
            trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS", submitted_at="2026-12-19T08:00:00Z"),
            trusted_review(f"PR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED", submitted_at="2026-12-19T08:10:00Z"),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")
        self.assertIn("ROUND 2 BLOCKED", desc)

    def test_stale_commit_human_approval_does_not_satisfy_new_head(self) -> None:
        reviews = [trusted_review(user=REVIEWER, association="COLLABORATOR", state="APPROVED", commit_id=OTHER)]
        state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")

    def test_round_zero_marker_does_not_pass_gate(self) -> None:
        reviews = [trusted_review(f"PR-REVIEW: ROUND 0 BASE {BASE} HEAD {HEAD} PASS")]
        state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")

    def test_public_repo_untrusted_or_missing_association_cannot_spoof_pass(self) -> None:
        for assoc in ("NONE", "CONTRIBUTOR", "FIRST_TIME_CONTRIBUTOR", "FIRST_TIMER", "MANNEQUIN", "", None):
            with self.subTest(assoc=assoc):
                comment = {"user": STRANGER, "body": f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS"}
                review = {"user": STRANGER, "commit_id": HEAD, "state": "APPROVED"}
                if assoc is not None:
                    comment["author_association"] = assoc
                    review["author_association"] = assoc
                state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=[review], comments=[comment])
                self.assertEqual(state, "failure")

    def test_public_repo_bot_cannot_spoof_marker(self) -> None:
        for user in (
            BOT,
            {"login": "helper[BOT]", "type": "User"},
            {"login": "bot-user", "type": "bot"},
            {"login": "org-account", "type": "Organization"},
            {"login": "ghost-import", "type": "Mannequin"},
            {"login": "missing-type"},
            {"login": "empty-type", "type": ""},
        ):
            with self.subTest(user=user):
                comments = [trusted_comment(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS", user=user, association="OWNER")]
                reviews = [trusted_review(user=user, association="OWNER", state="APPROVED")]
                state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=comments)
                self.assertEqual(state, "failure")

    def test_dismissed_review_does_not_resurrect_superseded_approval_or_changes_requested(self) -> None:
        # APPROVED -> CHANGES_REQUESTED (dismissed) must not resurrect stale APPROVED.
        reviews_a = [
            trusted_review(user=REVIEWER, association="COLLABORATOR", state="APPROVED", submitted_at="2026-12-19T08:00:00Z"),
            trusted_review(user=REVIEWER, association="COLLABORATOR", state="DISMISSED", submitted_at="2026-12-19T08:05:00Z"),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews_a, comments=[])
        self.assertEqual(state, "failure")
        self.assertIn("Missing PR-REVIEW PASS", desc)

        # CHANGES_REQUESTED -> APPROVED (dismissed) must not resurrect stale CHANGES_REQUESTED.
        reviews_b = [
            trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS", submitted_at="2026-12-19T07:55:00Z"),
            trusted_review(user=REVIEWER, association="COLLABORATOR", state="CHANGES_REQUESTED", submitted_at="2026-12-19T08:00:00Z"),
            trusted_review(user=REVIEWER, association="COLLABORATOR", state="DISMISSED", submitted_at="2026-12-19T08:05:00Z"),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews_b, comments=[])
        self.assertEqual(state, "success")
        self.assertIn("ROUND 1 PASS", desc)

    def test_human_decisions_use_case_insensitive_login_keys(self) -> None:
        reviews = [
            trusted_review(user={"login": "Bob", "type": "User"}, association="COLLABORATOR", state="APPROVED"),
            trusted_review(user={"login": "bob", "type": "User"}, association="COLLABORATOR", state="CHANGES_REQUESTED"),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=[])
        self.assertEqual(state, "failure")
        self.assertIn("@bob", desc)

        reviews_dismissed = [
            trusted_review(user={"login": "Bob", "type": "User"}, association="COLLABORATOR", state="APPROVED"),
            trusted_review(user={"login": "bob", "type": "User"}, association="COLLABORATOR", state="DISMISSED"),
        ]
        state, _ = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews_dismissed, comments=[])
        self.assertEqual(state, "failure")

    def test_gh_api_json_flattens_paginated_slurp_pages(self) -> None:
        cases = (
            ('[[{"id": 1}], [{"id": 2}, {"id": 3}]]', [{"id": 1}, {"id": 2}, {"id": 3}]),
            ('[[]]', []),
            ('[[], [{"id": 7}], []]', [{"id": 7}]),
        )
        for raw, expected in cases:
            with self.subTest(raw=raw), patch.object(gate.subprocess, "check_output", return_value=raw):
                self.assertEqual(expected, gate.gh_api_json("repos/wenshiqi0/Kite/pulls/1/reviews?per_page=100", paginate=True))

    def test_public_repo_untrusted_comment_or_review_cannot_poison_valid_pass(self) -> None:
        reviews = [
            trusted_review(f"PR-REVIEW: ROUND 1 BASE {BASE} HEAD {HEAD} PASS", submitted_at="2026-12-19T08:00:00Z"),
            trusted_review(
                f"PR-REVIEW: ROUND 99 BASE {BASE} HEAD {HEAD} BLOCKED",
                user=STRANGER,
                association="NONE",
                state="CHANGES_REQUESTED",
                submitted_at="2026-12-19T08:10:00Z",
            ),
        ]
        comments = [
            trusted_comment(
                f"PR-REVIEW: ROUND 100 BASE {BASE} HEAD {HEAD} BLOCKED",
                user=STRANGER,
                association="CONTRIBUTOR",
                created_at="2026-12-19T08:11:00Z",
            ),
        ]
        state, desc = gate.evaluate_gate(head_sha=HEAD, pr_author="alice", reviews=reviews, comments=comments)
        self.assertEqual(state, "success")
        self.assertIn("ROUND 1 PASS", desc)

    def test_main_skips_draft_closed_and_fork_prs_fail_closed(self) -> None:
        env = {"GITHUB_REPOSITORY": "wenshiqi0/Kite", "PR_NUMBER": "42", "GITHUB_RUN_ID": "123"}
        cases = (
            {"state": "closed", "draft": False, "head": {"repo": {"full_name": "wenshiqi0/Kite"}, "sha": HEAD}},
            {"state": "open", "draft": True, "head": {"repo": {"full_name": "wenshiqi0/Kite"}, "sha": HEAD}},
            {"state": "open", "draft": False, "head": {"repo": {"full_name": "mallory/Kite"}, "sha": HEAD}},
            {"state": "open", "draft": False, "head": {"repo": None, "sha": HEAD}},
        )
        for pr in cases:
            with self.subTest(pr=pr), patch.dict(os.environ, env, clear=False), \
                    patch.object(gate, "gh_api_json", return_value=pr), \
                    patch.object(gate, "_post_status") as post:
                self.assertEqual(0, gate.main([]))
                post.assert_not_called()

    def test_main_posts_error_status_when_bun_or_parse5_verifier_fails(self) -> None:
        pr = {
            "state": "open",
            "draft": False,
            "user": {"login": "alice"},
            "head": {"repo": {"full_name": "wenshiqi0/Kite"}, "sha": HEAD},
        }
        blocked = [trusted_comment(f"PR-REVIEW: ROUND 2 BASE {BASE} HEAD {HEAD} BLOCKED")]
        for extra_env in (
            {"KITE_PR_REVIEW_BUN": "/nonexistent/bun-missing"},
            {"KITE_PR_REVIEW_PARSE5": "/nonexistent/parse5-missing.js"},
        ):
            env = {
                "GITHUB_REPOSITORY": "wenshiqi0/Kite",
                "PR_NUMBER": "42",
                "GITHUB_RUN_ID": "123",
                **extra_env,
            }
            with self.subTest(env=extra_env), patch.dict(os.environ, env, clear=False), \
                    patch.object(gate, "gh_api_json", side_effect=[pr, [], blocked]), \
                    patch.object(gate, "_post_status") as post:
                self.assertEqual(1, gate.main([]))
                post.assert_called_once()
                repo_arg, sha_arg, state_arg, desc_arg, url_arg = post.call_args[0]
                self.assertEqual(("wenshiqi0/Kite", HEAD, "error"), (repo_arg, sha_arg, state_arg))
                self.assertIn("pr-review-gate error:", desc_arg)
                self.assertEqual("https://github.com/wenshiqi0/Kite/actions/runs/123", url_arg)

    def test_main_post_error_flag_overrides_stale_success_without_bun_and_skips_ineligible_prs(self) -> None:
        env = {
            "GITHUB_REPOSITORY": "wenshiqi0/Kite",
            "PR_NUMBER": "42",
            "GITHUB_RUN_ID": "999",
            "KITE_PR_REVIEW_BUN": "/nonexistent/bun-missing",
            "KITE_PR_REVIEW_PARSE5": "/nonexistent/parse5-missing.js",
        }
        open_pr = {
            "state": "open",
            "draft": False,
            "user": {"login": "alice"},
            "head": {"repo": {"full_name": "wenshiqi0/Kite"}, "sha": HEAD},
        }
        with patch.dict(os.environ, env, clear=False), \
                patch.object(gate, "gh_api_json", return_value=open_pr), \
                patch.object(gate, "_post_status") as post:
            self.assertEqual(0, gate.main(["--post-pending", "Evaluating pr-review-gate"]))
            post.assert_called_once_with(
                "wenshiqi0/Kite",
                HEAD,
                "pending",
                "Evaluating pr-review-gate",
                "https://github.com/wenshiqi0/Kite/actions/runs/999",
            )

        with patch.dict(os.environ, env, clear=False), \
                patch.object(gate, "gh_api_json", return_value=open_pr), \
                patch.object(gate, "_post_status") as post:
            self.assertEqual(0, gate.main(["--post-error", "pr-review-gate workflow failed; check Actions log"]))
            post.assert_called_once_with(
                "wenshiqi0/Kite",
                HEAD,
                "error",
                "pr-review-gate workflow failed; check Actions log",
                "https://github.com/wenshiqi0/Kite/actions/runs/999",
            )

        for skipped_pr in (
            {"state": "closed", "draft": False, "head": {"repo": {"full_name": "wenshiqi0/Kite"}, "sha": HEAD}},
            {"state": "open", "draft": True, "head": {"repo": {"full_name": "wenshiqi0/Kite"}, "sha": HEAD}},
            {"state": "open", "draft": False, "head": {"repo": {"full_name": "mallory/Kite"}, "sha": HEAD}},
        ):
            for flag in (["--post-pending", "pending"], ["--post-error", "workflow failed"]):
                with self.subTest(pr=skipped_pr, flag=flag), patch.dict(os.environ, env, clear=False), \
                        patch.object(gate, "gh_api_json", return_value=skipped_pr), \
                        patch.object(gate, "_post_status") as post:
                    self.assertEqual(0, gate.main(flag))
                    post.assert_not_called()

    def test_resolve_parse5_entry_falls_back_to_git_common_dir_in_detached_worktree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            wt = Path(tmp) / "worktree"
            root.mkdir()
            git = lambda *args: subprocess.run(
                ["git", "-C", str(root), *args],
                check=True,
                capture_output=True,
                text=True,
            )
            git("init", "-q")
            git("config", "user.email", "test@example.com")
            git("config", "user.name", "Test")
            (root / "scripts").mkdir()
            (root / "scripts" / "pr_review_gate.py").write_text("# stub\n", encoding="utf-8")
            git("add", "scripts/pr_review_gate.py")
            git("commit", "-q", "-m", "init")
            git("worktree", "add", "-q", "--detach", str(wt), "HEAD")

            shared_parse5 = root / "node_modules" / "parse5" / "dist" / "index.js"
            shared_parse5.parent.mkdir(parents=True)
            shared_parse5.write_text(
                "export function parseFragment() {}\nexport class Parser {}\nexport const InsertionMode = { AFTER_BODY: 18, IN_FRAMESET: 19, AFTER_AFTER_BODY: 21 };\n",
                encoding="utf-8",
            )

            env = {k: v for k, v in os.environ.items() if k != "KITE_PR_REVIEW_PARSE5"}
            with patch.dict(os.environ, env, clear=True), \
                    patch.object(gate, "__file__", str(wt / "scripts" / "pr_review_gate.py")):
                self.assertEqual(str(shared_parse5.resolve()), gate._resolve_parse5_entry())


if __name__ == "__main__":
    unittest.main()
