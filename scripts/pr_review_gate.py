#!/usr/bin/env python3
"""pr_review_gate.py — Lightweight CI gate verifying PR-REVIEW PASS or human approval on current HEAD.

Posts a GitHub Commit Status (context: `pr-review-gate`) directly onto the PR's current `head.sha`,
so `pull_request`, `pull_request_review`, and `issue_comment` events all update the exact PR commit
status without running any LLM in CI.

Because `wenshiqi0/Kite` is a public repository, only non-bot users with a trusted repository
association (`OWNER`, `MEMBER`, `COLLABORATOR`) are accepted for both `PR-REVIEW` markers and
human GitHub review decisions; entries with missing or untrusted associations fail closed.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from typing import Any, Iterator, NamedTuple

STATUS_CONTEXT = "pr-review-gate"
TRUSTED_AUTHOR_ASSOCIATIONS = frozenset({"OWNER", "MEMBER", "COLLABORATOR"})
SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")
THEMATIC_BREAK_RE = re.compile(r"^[ ]{0,3}(?:(?:\*[ ]*){3,}|(?:-[ ]*){3,}|(?:_[ ]*){3,})$")
LIST_MARKER_RE = re.compile(r"^([ ]{0,3})([-+*]|\d{1,9}[.)])(?:([ ]+)(.*)|([ ]*))$")
FENCE_OPEN_RE = re.compile(r"^[ ]{0,3}(`{3,}|~{3,})(.*)$")
MARKER_RE = re.compile(
    r"^PR-REVIEW:[ \t]+ROUND[ \t]+(\d+)[ \t]+BASE[ \t]+([0-9a-fA-F]{40})[ \t]+HEAD[ \t]+([0-9a-fA-F]{40})[ \t]+(PASS|BLOCKED)[ \t]*$",
    re.ASCII,
)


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


def _final_marker_match(body: str) -> re.Match[str] | None:
    lines = re.split(r"\r?\n", body)
    while lines and not lines[-1].strip():
        lines.pop()
    if not lines:
        return None
    # Track CommonMark block containers (blockquotes and list items) plus any fenced code block
    # open inside the innermost container so fenced code blocks inside lists or quotes close
    # properly and cannot swallow a top-level PR-REVIEW conclusion line.
    containers: list[tuple[str, int]] = []
    fence: tuple[str, int] | None = None
    for raw_line in lines[:-1]:
        line = raw_line.expandtabs(4)
        pos = 0
        matched = 0
        for kind, req_indent in containers:
            if kind == "quote":
                spaces = len(line[pos:]) - len(line[pos:].lstrip(" "))
                if spaces <= 3 and line[pos + spaces : pos + spaces + 1] == ">":
                    pos += spaces + 1
                    if line[pos : pos + 1] == " ":
                        pos += 1
                    matched += 1
                else:
                    break
            else:
                rest = line[pos:]
                if not rest.strip():
                    pos = len(line)
                    matched += 1
                else:
                    spaces = len(rest) - len(rest.lstrip(" "))
                    if spaces >= req_indent:
                        pos += req_indent
                        matched += 1
                    else:
                        break
        if matched < len(containers):
            containers = containers[:matched]
            fence = None
        if fence is not None:
            fence_char, fence_len = fence
            if re.match(rf"^[ ]{{0,3}}{re.escape(fence_char)}{{{fence_len},}}[ ]*$", line[pos:]):
                fence = None
            continue
        while pos < len(line):
            rest = line[pos:]
            spaces = len(rest) - len(rest.lstrip(" "))
            if spaces > 3:
                break
            if rest[spaces : spaces + 1] == ">":
                containers.append(("quote", 0))
                pos += spaces + 1
                if line[pos : pos + 1] == " ":
                    pos += 1
                continue
            if not THEMATIC_BREAK_RE.match(rest):
                item = LIST_MARKER_RE.match(rest)
                if item:
                    indent_str, marker, after_spaces, tail, _ = item.groups()
                    after_len = len(after_spaces or "")
                    if not (tail or "").strip() or after_len >= 5:
                        req_indent = len(indent_str) + len(marker) + 1
                        advance = len(indent_str) + len(marker) + (1 if after_len >= 1 else 0)
                    else:
                        req_indent = len(indent_str) + len(marker) + after_len
                        advance = req_indent
                    containers.append(("list", req_indent))
                    pos += advance
                    continue
            break
        opened = FENCE_OPEN_RE.match(line[pos:])
        if opened:
            delim, info = opened.groups()
            if not (delim[0] == "`" and "`" in info):
                fence = (delim[0], len(delim))
    # MARKER_RE requires column 0 ("^PR-REVIEW:"), which exits any open quote/list container
    # (and any fence nested inside it). Only an unclosed top-level fence can enclose lines[-1].
    if not containers and fence is not None:
        return None
    return MARKER_RE.match(lines[-1])


def review_markers(entries: list[dict[str, Any]]) -> Iterator[Marker]:
    for entry in entries:
        if not isinstance(entry, dict) or str(entry.get("state") or "").upper() in {"DISMISSED", "PENDING"}:
            continue
        if not is_trusted_author(entry):
            continue
        match = _final_marker_match(str(entry.get("body") or ""))
        if not match:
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
