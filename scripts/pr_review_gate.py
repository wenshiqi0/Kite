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
SETEXT_UNDERLINE_RE = re.compile(r"^[ ]{0,3}(?:=+|-+)[ ]*$")
ATX_HEADING_RE = re.compile(r"^[ ]{0,3}#{1,6}(?:[ ]|$)")
LIST_MARKER_RE = re.compile(r"^([ ]{0,3})([-+*]|\d{1,9}[.)])(?:([ ]+)(.*)|([ ]*))$")
FENCE_OPEN_RE = re.compile(r"^[ ]{0,3}(`{3,}|~{3,})(.*)$")
HTML_TYPE1_OPEN_RE = re.compile(r"^[ ]{0,3}<(?:pre|script|style|textarea)(?:[ \t>]|$)", re.IGNORECASE)
HTML_TYPE1_CLOSE_RE = re.compile(r"</(?:pre|script|style|textarea)>", re.IGNORECASE)
HTML_TYPE6_OPEN_RE = re.compile(
    r"^[ ]{0,3}</?(?:address|article|aside|base|basefont|blockquote|body|caption|center|col|colgroup|dd|details|dialog|dir|div|dl|dt|fieldset|figcaption|figure|footer|form|frame|frameset|h1|h2|h3|h4|h5|h6|head|header|hr|html|iframe|legend|li|link|main|menu|menuitem|nav|noframes|ol|optgroup|option|p|param|search|section|summary|table|tbody|td|tfoot|th|thead|title|tr|track|ul)(?:[ \t/>]|$)",
    re.IGNORECASE,
)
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


def _html_block_open(rest: str) -> int | None:
    if HTML_TYPE1_OPEN_RE.match(rest):
        return 1
    stripped = rest.lstrip(" ")
    if len(rest) - len(stripped) > 3:
        return None
    if stripped.startswith("<!--"):
        return 2
    if stripped.startswith("<?"):
        return 3
    if len(stripped) >= 3 and stripped.startswith("<!") and stripped[2].isalpha():
        return 4
    if stripped.startswith("<![CDATA["):
        return 5
    if HTML_TYPE6_OPEN_RE.match(rest):
        return 6
    return None


def _html_block_closes(kind: int, rest: str) -> bool:
    if kind == 1:
        return bool(HTML_TYPE1_CLOSE_RE.search(rest))
    if kind == 2:
        return "-->" in rest
    if kind == 3:
        return "?>" in rest
    if kind == 4:
        return ">" in rest
    if kind == 5:
        return "]]>" in rest
    return False


def _final_marker_match(body: str) -> re.Match[str] | None:
    lines = re.split(r"\r?\n", body)
    while lines and not lines[-1].strip():
        lines.pop()
    if not lines:
        return None
    # Track CommonMark block containers (blockquotes and list items) and leaf blocks
    # (paragraph, fenced code, indented code, HTML blocks 1-6) per CommonMark §4-§5 so
    # paragraph continuation, list-interruption rules (ordered list interrupts paragraph
    # only for non-empty `1.`/`1)`; bullet list only when non-empty), and nested fences
    # match real CommonMark/GFM block boundaries.
    containers: list[tuple[str, int]] = []
    leaf: tuple[Any, ...] | None = None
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
        all_matched = matched == len(containers)

        if leaf is not None and leaf[0] == "fence":
            if all_matched:
                _, fence_char, fence_len = leaf
                if re.match(rf"^[ ]{{0,3}}{re.escape(fence_char)}{{{fence_len},}}[ ]*$", line[pos:]):
                    leaf = None
                continue
            containers = containers[:matched]
            leaf = None
        elif leaf is not None and leaf[0] == "html":
            if all_matched:
                html_kind = leaf[1]
                rest = line[pos:]
                if html_kind == 6:
                    if not rest.strip():
                        leaf = None
                elif _html_block_closes(html_kind, rest):
                    leaf = None
                continue
            containers = containers[:matched]
            leaf = None
        elif leaf is not None and leaf[0] == "indented_code":
            if all_matched:
                rest = line[pos:]
                if not rest.strip() or (len(rest) - len(rest.lstrip(" "))) >= 4:
                    continue
                leaf = None
            else:
                containers = containers[:matched]
                leaf = None

        if not line[pos:].strip():
            containers = containers[:matched]
            leaf = None
            continue

        interrupting = leaf == ("paragraph",) and all_matched
        new_containers: list[tuple[str, int]] = []
        cur_pos = pos
        closed_line = False
        while cur_pos < len(line):
            rest = line[cur_pos:]
            spaces = len(rest) - len(rest.lstrip(" "))
            if spaces > 3:
                break
            if rest[spaces : spaces + 1] == ">":
                new_containers.append(("quote", 0))
                cur_pos += spaces + 1
                if line[cur_pos : cur_pos + 1] == " ":
                    cur_pos += 1
                interrupting = False
                continue
            if interrupting and not new_containers and all_matched and SETEXT_UNDERLINE_RE.match(rest):
                leaf = None
                closed_line = True
                break
            if THEMATIC_BREAK_RE.match(rest):
                containers = containers[:matched] + new_containers
                leaf = None
                closed_line = True
                break
            item = LIST_MARKER_RE.match(rest)
            if item:
                indent_str, marker, after_spaces, tail, _ = item.groups()
                has_content = bool((tail or "").strip())
                if interrupting:
                    if marker[-1] in ".)":
                        can_interrupt = has_content and int(marker[:-1]) == 1
                    else:
                        can_interrupt = has_content
                    if not can_interrupt:
                        break
                after_len = len(after_spaces or "")
                if not has_content or after_len >= 5:
                    req_indent = len(indent_str) + len(marker) + 1
                    advance = len(indent_str) + len(marker) + (1 if after_len >= 1 else 0)
                else:
                    req_indent = len(indent_str) + len(marker) + after_len
                    advance = req_indent
                new_containers.append(("list", req_indent))
                cur_pos += advance
                interrupting = False
                continue
            break
        if closed_line:
            continue

        rest = line[cur_pos:]
        if not rest.strip():
            containers = containers[:matched] + new_containers
            leaf = None
            continue
        spaces = len(rest) - len(rest.lstrip(" "))
        if spaces >= 4:
            if leaf == ("paragraph",) and not new_containers:
                continue
            containers = containers[:matched] + new_containers
            leaf = ("indented_code",)
            continue
        if ATX_HEADING_RE.match(rest):
            containers = containers[:matched] + new_containers
            leaf = None
            continue
        opened = FENCE_OPEN_RE.match(rest)
        if opened:
            delim, info = opened.groups()
            if not (delim[0] == "`" and "`" in info):
                containers = containers[:matched] + new_containers
                leaf = ("fence", delim[0], len(delim))
                continue
        if THEMATIC_BREAK_RE.match(rest):
            containers = containers[:matched] + new_containers
            leaf = None
            continue
        html_kind = _html_block_open(rest)
        if html_kind is not None:
            containers = containers[:matched] + new_containers
            leaf = None if _html_block_closes(html_kind, rest) else ("html", html_kind)
            continue
        if new_containers:
            containers = containers[:matched] + new_containers
            leaf = ("paragraph",)
        elif leaf == ("paragraph",):
            # Paragraph continuation (including lazy continuation if not all_matched).
            continue
        else:
            containers = containers[:matched]
            leaf = ("paragraph",)

    # MARKER_RE requires column 0 ("^PR-REVIEW:"), which exits any open quote/list container
    # (and any non-lazy fence/HTML block nested inside it). Only an unclosed top-level fenced
    # code block or opaque HTML block (types 1-5: pre/script/style/textarea/comment/PI/CDATA)
    # can enclose or hide lines[-1].
    if not containers and leaf is not None and (leaf[0] == "fence" or (leaf[0] == "html" and leaf[1] in {1, 2, 3, 4, 5})):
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
