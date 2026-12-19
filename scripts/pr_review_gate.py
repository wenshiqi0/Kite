#!/usr/bin/env python3
"""pr_review_gate.py — Lightweight CI gate verifying PR-REVIEW PASS or human approval on current HEAD.

Posts a GitHub Commit Status (context: `pr-review-gate`) directly onto the PR's current `head.sha`,
so `pull_request`, `pull_request_review`, and `issue_comment` events all update the exact PR commit
status without running any LLM in CI.

Because `wenshiqi0/Kite` is a public repository, only non-bot users with a trusted repository
association (`OWNER`, `MEMBER`, `COLLABORATOR`) are accepted for both `PR-REVIEW` markers and
human GitHub review decisions; entries with missing or untrusted associations fail closed.

Candidate `PR-REVIEW:` markers on the final non-empty line are verified against GitHub-compatible
CommonMark/GFM parsing via `Bun.markdown` (`bun` runtime) + stdlib `html.parser` so code fences,
HTML blocks (types 1-7), lists, blockquotes, tables, and inline wrappers/HTML tags cannot spoof
or swallow a standalone conclusion marker.
"""

from __future__ import annotations

from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from typing import Any, Iterator, NamedTuple

STATUS_CONTEXT = "pr-review-gate"
TRUSTED_AUTHOR_ASSOCIATIONS = frozenset({"OWNER", "MEMBER", "COLLABORATOR"})
SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")
MARKER_RE = re.compile(
    r"^PR-REVIEW:[ \t]+ROUND[ \t]+(\d+)[ \t]+BASE[ \t]+([0-9a-fA-F]{40})[ \t]+HEAD[ \t]+([0-9a-fA-F]{40})[ \t]+(PASS|BLOCKED)[ \t]*$",
    re.ASCII,
)
VOID_HTML_TAGS = frozenset({
    "area", "base", "br", "col", "embed", "hr", "img",
    "input", "link", "meta", "param", "source", "track", "wbr",
})
RAWTEXT_HTML_TAGS = frozenset({
    "script", "style", "textarea", "title", "xmp",
    "iframe", "noembed", "noscript", "plaintext",
})
BUN_VERIFY_TIMEOUT_SECS = 15

# Verify candidate Markdown bodies in a single Bun invocation using Bun's native CommonMark/GFM
# parser (`Bun.markdown.render` + `Bun.markdown.html`). Zero shell interpolation; payload comes
# via stdin JSON.
_BUN_MARKDOWN_VERIFIER_JS = r"""
import { readFileSync } from "node:fs";

const GFM = { tables: true, strikethrough: true, tasklists: true, autolinks: true };
const items = JSON.parse(readFileSync(0, "utf8"));
if (!Array.isArray(items)) {
  throw new Error("Expected JSON array of verification candidates");
}

const results = items.map(({ body, marker }) => {
  if (typeof body !== "string" || typeof marker !== "string" || body.includes("\0")) {
    return { ok: false, html: "" };
  }
  const tok = "K" + crypto.randomUUID().replaceAll("-", "");
  if (body.includes(tok)) {
    return { ok: false, html: "" };
  }
  const nodes = [];
  const block = (kind) => (children) => {
    const id = nodes.length;
    nodes.push({ kind, children: typeof children === "string" ? children : "" });
    return `\x00${tok}:${id}\x00`;
  };
  const inlineSentinel = `\x00${tok}:I\x00`;
  const inline = () => inlineSentinel;

  const rendered = Bun.markdown.render(
    body,
    {
      heading: block("heading"),
      paragraph: block("paragraph"),
      blockquote: block("blockquote"),
      code: block("code"),
      list: block("list"),
      listItem: block("listItem"),
      table: block("table"),
      hr: block("hr"),
      html: block("html"),
      strong: inline,
      emphasis: inline,
      codespan: inline,
      link: inline,
      image: inline,
      strikethrough: inline,
      text: (value) => value,
      softbreak: () => "\n",
      linebreak: () => "\n",
    },
    GFM,
  );

  const tokenRe = new RegExp(`\\x00${tok}:(\\d+)\\x00`, "g");
  const topIds = [];
  for (const match of rendered.matchAll(tokenRe)) {
    topIds.push(Number(match[1]));
  }
  if (topIds.length === 0 || rendered.replace(tokenRe, "").trim() !== "") {
    return { ok: false, html: "" };
  }
  const last = nodes[topIds[topIds.length - 1]];
  if (!last || last.kind !== "paragraph") {
    return { ok: false, html: "" };
  }
  const lines = last.children.split("\n");
  while (lines.length > 0 && lines[lines.length - 1] === "") {
    lines.pop();
  }
  if (lines.length === 0 || lines[lines.length - 1] !== marker) {
    return { ok: false, html: "" };
  }
  return { ok: true, html: Bun.markdown.html(body, GFM) };
});

process.stdout.write(JSON.stringify(results));
"""


def _is_bot(user: dict[str, Any] | None) -> bool:
    if not isinstance(user, dict):
        return True
    login = str(user.get("login") or "").strip()
    user_type = str(user.get("type") or "").strip().lower()
    return not login or user_type != "user" or login.lower().endswith("[bot]")


def is_trusted_author(entry: dict[str, Any]) -> bool:
    if not isinstance(entry, dict):
        return False
    if _is_bot(entry.get("user")):
        return False
    association = str(entry.get("author_association") or "").upper()
    return association in TRUSTED_AUTHOR_ASSOCIATIONS


class Marker(NamedTuple):
    round: int
    timestamp: str
    base: str
    head: str
    verdict: str


def _raw_final_marker(body: str) -> tuple[str, re.Match[str]] | None:
    # CommonMark §2.1 line endings (CRLF, bare CR, LF) and blank lines ([ \t]*).
    lines = re.split(r"\r\n|\r|\n", body)
    while lines and not lines[-1].strip(" \t"):
        lines.pop()
    if not lines:
        return None
    raw_line = lines[-1]
    match = MARKER_RE.match(raw_line)
    if not match:
        return None
    return raw_line.rstrip(" \t"), match


def _resolve_bun_binary() -> str:
    override = os.environ.get("KITE_PR_REVIEW_BUN")
    if override is not None:
        candidate = override.strip()
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
        raise RuntimeError(f"Configured KITE_PR_REVIEW_BUN is not executable: {override!r}")
    found = shutil.which("bun")
    if found:
        return found
    fallback = Path.home() / ".bun" / "bin" / "bun"
    if fallback.is_file() and os.access(fallback, os.X_OK):
        return str(fallback)
    raise RuntimeError("bun runtime is required to verify PR-REVIEW Markdown markers")


class _FinalParagraphParser(HTMLParser):
    def __init__(self, expected_line: str) -> None:
        super().__init__(convert_charrefs=True)
        self.expected_line = expected_line
        self.at_line_start = True
        self.rawtext_tag: str | None = None
        self.in_p = False
        self.inner_tags: list[str] = []
        self.direct_chunks: list[str] = []
        self.last_p_valid = False

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        if self.rawtext_tag is not None:
            return
        was_line_start = self.at_line_start
        self.at_line_start = False
        if not self.in_p:
            if t == "p" and was_line_start:
                self.in_p = True
                self.inner_tags = []
                self.direct_chunks = []
                self.last_p_valid = False
            elif t in RAWTEXT_HTML_TAGS:
                self.rawtext_tag = t
            return
        if t == "br":
            if not self.inner_tags:
                self.direct_chunks.append("\n")
            return
        if t not in VOID_HTML_TAGS:
            self.inner_tags.append(t)
            self.direct_chunks.append("\n\0")
            if t in RAWTEXT_HTML_TAGS:
                self.rawtext_tag = t

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if self.rawtext_tag is not None:
            return
        t = tag.lower()
        if t in VOID_HTML_TAGS:
            self.at_line_start = False
            if self.in_p and not self.inner_tags and t == "br":
                self.direct_chunks.append("\n")
            return
        # HTML5 ignores trailing `/` on non-void tags (e.g. `<span />`, `<code />`, `<script />`);
        # they remain open and wrap subsequent text.
        self.handle_starttag(tag, attrs)

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if self.rawtext_tag is not None:
            if self.rawtext_tag == "plaintext" or t != self.rawtext_tag:
                return
            self.rawtext_tag = None
            self.at_line_start = False
            if self.in_p:
                for idx in range(len(self.inner_tags) - 1, -1, -1):
                    if self.inner_tags[idx] == t:
                        del self.inner_tags[idx:]
                        break
            return
        self.at_line_start = False
        if not self.in_p:
            return
        if t == "p" and not self.inner_tags:
            lines = re.split(r"\r\n|\r|\n", "".join(self.direct_chunks))
            while lines and not lines[-1]:
                lines.pop()
            self.last_p_valid = bool(lines and lines[-1] == self.expected_line)
            self.in_p = False
            return
        if t == "p":
            self.last_p_valid = False
            self.in_p = False
            self.inner_tags = []
            return
        for idx in range(len(self.inner_tags) - 1, -1, -1):
            if self.inner_tags[idx] == t:
                del self.inner_tags[idx:]
                break

    def handle_comment(self, data: str) -> None:
        if self.rawtext_tag is not None:
            return
        self.at_line_start = False

    def handle_data(self, data: str) -> None:
        if self.rawtext_tag is not None:
            return
        if data:
            self.at_line_start = data.endswith(("\n", "\r"))
        if self.in_p and not self.inner_tags:
            self.direct_chunks.append(data)


def _final_paragraph_marker_is_direct_text(html: str, expected_line: str) -> bool:
    parser = _FinalParagraphParser(expected_line)
    parser.feed(html)
    parser.close()
    return parser.rawtext_tag is None and not parser.in_p and parser.last_p_valid


def _verify_markdown_markers(candidates: list[tuple[str, str]]) -> list[bool]:
    if not candidates:
        return []
    bun = _resolve_bun_binary()
    payload = json.dumps([{"body": body, "marker": expected} for body, expected in candidates])
    try:
        proc = subprocess.run(
            [bun, "-e", _BUN_MARKDOWN_VERIFIER_JS],
            input=payload,
            capture_output=True,
            text=True,
            timeout=BUN_VERIFY_TIMEOUT_SECS,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f"Failed to verify PR-REVIEW Markdown via bun: {exc}") from exc
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip()
        raise RuntimeError(f"Bun Markdown verifier exited with {proc.returncode}: {detail}")
    try:
        parsed = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"Invalid JSON from Bun Markdown verifier: {exc}") from exc
    if not isinstance(parsed, list) or len(parsed) != len(candidates):
        raise RuntimeError("Unexpected result shape from Bun Markdown verifier")

    verified: list[bool] = []
    for (_, expected_line), item in zip(candidates, parsed):
        if not isinstance(item, dict) or not item.get("ok"):
            verified.append(False)
            continue
        html = item.get("html")
        verified.append(isinstance(html, str) and _final_paragraph_marker_is_direct_text(html, expected_line))
    return verified


def _final_marker_match(body: str) -> re.Match[str] | None:
    raw = _raw_final_marker(body)
    if raw is None:
        return None
    expected_line, match = raw
    return match if _verify_markdown_markers([(body, expected_line)])[0] else None


def review_markers(entries: list[dict[str, Any]]) -> Iterator[Marker]:
    candidates: list[tuple[dict[str, Any], str, str, re.Match[str]]] = []
    for entry in entries:
        if not isinstance(entry, dict) or str(entry.get("state") or "").upper() in {"DISMISSED", "PENDING"}:
            continue
        if not is_trusted_author(entry):
            continue
        body = str(entry.get("body") or "")
        raw = _raw_final_marker(body)
        if raw is None:
            continue
        expected_line, match = raw
        candidates.append((entry, body, expected_line, match))

    if not candidates:
        return

    verdicts = _verify_markdown_markers([(body, expected) for _, body, expected, _ in candidates])
    for (entry, _, _, match), ok in zip(candidates, verdicts):
        if not ok:
            continue
        ts = str(entry.get("submitted_at") or entry.get("updated_at") or entry.get("created_at") or "")
        number, base, head, verdict = match.groups()
        yield Marker(int(number), ts, base.lower(), head.lower(), verdict)


def human_decisions(head_sha: str, pr_author: str, reviews: list[dict[str, Any]]) -> tuple[list[str], list[str]]:
    # Collect non-author trusted human decisive review states on current head_sha first:
    # an active human CHANGES_REQUESTED always blocks, even if a PR-REVIEW PASS marker exists.
    reviewer_states: dict[str, tuple[str, str]] = {}
    for review in reviews:
        if not isinstance(review, dict):
            continue
        if str(review.get("commit_id") or "").lower() != head_sha.lower():
            continue
        state = str(review.get("state") or "").upper()
        if state == "DISMISSED":
            if not _is_bot(review.get("user")):
                login = str((review.get("user") or {}).get("login") or "").strip()
                if login:
                    reviewer_states.pop(login.lower(), None)
            continue
        if not is_trusted_author(review):
            continue
        user = review.get("user")
        login = str((user or {}).get("login") or "").strip()
        if not login or login.lower() == pr_author.lower():
            continue
        if state in {"APPROVED", "CHANGES_REQUESTED"}:
            reviewer_states[login.lower()] = (login, state)

    approved_by = [login for login, st in reviewer_states.values() if st == "APPROVED"]
    changes_requested_by = [login for login, st in reviewer_states.values() if st == "CHANGES_REQUESTED"]
    return approved_by, changes_requested_by


def evaluate_gate(
    *,
    head_sha: str,
    pr_author: str,
    reviews: list[dict[str, Any]],
    comments: list[dict[str, Any]],
) -> tuple[str, str]:
    """Return (state, description) where state is 'success' or 'failure'."""
    sha7 = head_sha[:7]

    approved_by, changes_requested_by = human_decisions(head_sha, pr_author, reviews)
    if changes_requested_by:
        return "failure", f"Changes requested by @{changes_requested_by[-1]} for {sha7}"

    # 1. Find latest valid PR-REVIEW marker matching exact 40-char head_sha across active trusted reviews/comments.
    latest_marker = None
    target_head = head_sha.lower()
    for marker in review_markers(reviews + comments):
        if marker.round < 1:
            continue
        if marker.head == target_head and (latest_marker is None or marker[:2] >= latest_marker[:2]):
            latest_marker = marker

    if latest_marker is not None and latest_marker.verdict == "PASS":
        return "success", f"PR-REVIEW ROUND {latest_marker.round} PASS for {sha7}"

    # 2. Non-author trusted human GitHub APPROVED review on current head_sha also satisfies the gate
    #    (covers human-only PRs and explicit human ruling after a BLOCKED round; active human
    #    CHANGES_REQUESTED was already checked above and always blocks).
    if approved_by:
        return "success", f"Approved by @{approved_by[-1]} for {sha7}"

    if latest_marker is not None:
        return "failure", f"PR-REVIEW ROUND {latest_marker.round} BLOCKED for {sha7}"

    return (
        "failure",
        f"Missing PR-REVIEW PASS or human approval for {sha7}; see docs/pr-review-loop.md",
    )


def gh_api_json(path: str, *, paginate: bool = False) -> Any:
    cmd = ["gh", "api"]
    if paginate:
        cmd.append("--paginate")
        cmd.append("--slurp")
    cmd.append(path)
    out = subprocess.check_output(cmd, text=True)
    data = json.loads(out)
    if paginate:
        flattened: list[Any] = []
        for page in data:
            if isinstance(page, list):
                flattened.extend(page)
            elif page is not None:
                flattened.append(page)
        return flattened
    return data


def _post_status(repo: str, head_sha: str, state: str, description: str, target_url: str) -> None:
    cmd = [
        "gh", "api", f"repos/{repo}/statuses/{head_sha}",
        "-X", "POST",
        "-f", f"state={state}",
        "-f", f"context={STATUS_CONTEXT}",
        "-f", f"description={description[:140]}",
    ]
    if target_url:
        cmd += ["-f", f"target_url={target_url}"]
    subprocess.check_call(cmd, stdout=subprocess.DEVNULL)


def main() -> int:
    repo = os.environ["GITHUB_REPOSITORY"].strip()
    pr_number = os.environ["PR_NUMBER"].strip()
    server_url = os.environ.get("GITHUB_SERVER_URL", "https://github.com").rstrip("/")
    run_id = os.environ.get("GITHUB_RUN_ID", "").strip()
    target_url = f"{server_url}/{repo}/actions/runs/{run_id}" if run_id else ""

    pr = gh_api_json(f"repos/{repo}/pulls/{pr_number}")
    if pr.get("state") != "open":
        print(f"Skipping PR #{pr_number}: state={pr.get('state')!r}")
        return 0
    if pr.get("draft"):
        print(f"Skipping PR #{pr_number}: draft PR")
        return 0
    head_repo = ((pr.get("head") or {}).get("repo") or {}).get("full_name")
    if not head_repo or str(head_repo).lower() != repo.lower():
        print(f"Skipping PR #{pr_number}: fork or unknown head repo ({head_repo!r})")
        return 0

    head_sha = str((pr.get("head") or {}).get("sha") or "")
    if not SHA_RE.match(head_sha):
        raise ValueError(f"Invalid PR head SHA: {head_sha!r}")
    pr_author = str((pr.get("user") or {}).get("login") or "")
    reviews = gh_api_json(f"repos/{repo}/pulls/{pr_number}/reviews?per_page=100", paginate=True)
    comments = gh_api_json(f"repos/{repo}/issues/{pr_number}/comments?per_page=100", paginate=True)

    state, description = evaluate_gate(
        head_sha=head_sha,
        pr_author=pr_author,
        reviews=reviews,
        comments=comments,
    )
    print(f"PR #{pr_number} ({head_sha[:7]}): {state} — {description}")
    _post_status(repo, head_sha, state, description, target_url)
    return 0


if __name__ == "__main__":
    sys.exit(main())
