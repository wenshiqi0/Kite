#!/usr/bin/env python3
"""pr_review_gate.py — Lightweight CI gate verifying PR-REVIEW PASS or human approval on current HEAD.

Posts a GitHub Commit Status (context: `pr-review-gate`) directly onto the PR's current `head.sha`,
so `pull_request`, `pull_request_review`, and `issue_comment` events all update the exact PR commit
status without running any LLM in CI.

Because `wenshiqi0/Kite` is a public repository, only non-bot users with a trusted repository
association (`OWNER`, `MEMBER`, `COLLABORATOR`) are accepted for both `PR-REVIEW` markers and
human GitHub review decisions; entries with missing or untrusted associations fail closed.

Candidate `PR-REVIEW:` markers on the final non-empty line are verified against GitHub-compatible
CommonMark/GFM parsing via `Bun.markdown` (`bun` runtime) and WHATWG HTML5 tree construction via
`parse5`, so code fences, HTML blocks (types 1-7), lists, blockquotes, tables, and inline
wrappers/HTML tags cannot spoof or swallow a standalone conclusion marker.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import secrets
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
BUN_VERIFY_TIMEOUT_SECS = 15

# Verify candidate Markdown bodies in a single Bun invocation using:
#   Layer 1: Bun's native CommonMark/GFM parser (`Bun.markdown.render`)
#   Layer 2: WHATWG HTML5 fragment tree construction (`parse5.parseFragment(Bun.markdown.html(...))`)
# Each candidate has its exact raw final non-empty marker line replaced with a fresh per-item
# CSPRNG provenance nonce before parsing so earlier duplicate paragraphs or comments after
# `</body>`/`</html>` can never spoof the final line. Zero shell interpolation; payload comes via
# stdin JSON.
_BUN_MARKDOWN_VERIFIER_JS = r"""
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const GFM = { tables: true, strikethrough: true, tasklists: true, autolinks: true };
const HTML_NS = "http://www.w3.org/1999/xhtml";
const payload = JSON.parse(readFileSync(0, "utf8"));
if (!payload || typeof payload.parse5Entry !== "string" || !Array.isArray(payload.items)) {
  throw new Error("Expected JSON object with parse5Entry and items");
}

const { parseFragment, Parser, InsertionMode } = await import(pathToFileURL(payload.parse5Entry).href);
if (
  typeof parseFragment !== "function" ||
  typeof Parser !== "function" ||
  !InsertionMode ||
  typeof InsertionMode.AFTER_BODY !== "number"
) {
  throw new Error("Loaded parse5 module does not export parseFragment, Parser, and InsertionMode");
}

const ROOT_TAGS = new Set(["html", "body", "frameset"]);
const SCOPE_TAGS_BY_NS = new Map([
  [HTML_NS, new Set(["applet", "caption", "marquee", "object", "select", "table", "td", "template", "th"])],
  ["http://www.w3.org/2000/svg", new Set(["desc", "foreignObject", "title"])],
  ["http://www.w3.org/1998/Math/MathML", new Set(["annotation-xml", "mi", "mn", "mo", "ms", "mtext"])],
]);
const isAsciiWhitespace = (value) => !/[^\t\n\f\r ]/.test(value);

const currentScopeAnchor = (openElements) => {
  for (let idx = openElements.stackTop; idx > 0; idx = openElements.slotBelow(idx)) {
    const el = openElements.items[idx];
    if (el && SCOPE_TAGS_BY_NS.get(el.namespaceURI)?.has(el.nodeName)) {
      return el;
    }
  }
  return null;
};

const verifyDocumentRootBalance = (html) => {
  const docParser = new Parser({ sourceCodeLocationInfo: true });
  const seenStart = new WeakSet();
  const seenEnd = new WeakSet();
  const openRoots = { html: [], body: [], frameset: [] };

  const origStart = docParser._startTagOutsideForeignContent.bind(docParser);
  docParser._startTagOutsideForeignContent = (token) => {
    if (!seenStart.has(token)) {
      seenStart.add(token);
      if (docParser.openElements.tmplCount === 0 && ROOT_TAGS.has(token.tagName)) {
        openRoots[token.tagName].push(currentScopeAnchor(docParser.openElements));
      }
    }
    return origStart(token);
  };

  const origEnd = docParser._endTagOutsideForeignContent.bind(docParser);
  docParser._endTagOutsideForeignContent = (token) => {
    const first = !seenEnd.has(token);
    if (first) {
      seenEnd.add(token);
    }
    const inMain = first && docParser.openElements.tmplCount === 0;
    const scopeAnchor = inMain && ROOT_TAGS.has(token.tagName) ? currentScopeAnchor(docParser.openElements) : null;
    const beforeMode = docParser.insertionMode;
    const beforeTop = docParser.openElements.stackTop;
    const result = origEnd(token);
    if (inMain && ROOT_TAGS.has(token.tagName)) {
      const stack = openRoots[token.tagName];
      const acceptedByParser =
        (token.tagName === "body" && docParser.insertionMode === InsertionMode.AFTER_BODY) ||
        (token.tagName === "html" && docParser.insertionMode === InsertionMode.AFTER_AFTER_BODY) ||
        (token.tagName === "frameset" &&
          beforeMode === InsertionMode.IN_FRAMESET &&
          docParser.openElements.stackTop < beforeTop);
      if (stack.length > 0 && (acceptedByParser || scopeAnchor === stack[stack.length - 1])) {
        stack.pop();
      }
    }
    return result;
  };

  docParser.tokenizer.write(html, true);
  if (openRoots.html.length !== 0 || openRoots.body.length !== 0 || openRoots.frameset.length !== 0) {
    return false;
  }
  const htmlNode = docParser.document.childNodes?.find((n) => n.nodeName === "html");
  const bodyNode = htmlNode?.childNodes?.find((n) => n.nodeName === "body");
  return Boolean(htmlNode && bodyNode);
};

const verifyHtml = (html, nonce) => {
  const fragment = parseFragment(html, { sourceCodeLocationInfo: true });
  const kids = [...(fragment.childNodes ?? [])];
  while (
    kids.length > 0 &&
    kids[kids.length - 1].nodeName === "#text" &&
    isAsciiWhitespace(kids[kids.length - 1].value)
  ) {
    kids.pop();
  }
  const lastEl = kids[kids.length - 1];
  if (
    !lastEl ||
    lastEl.nodeName !== "p" ||
    lastEl.namespaceURI !== HTML_NS ||
    (lastEl.attrs?.length ?? 0) !== 0
  ) {
    return false;
  }
  const startOffset = lastEl.sourceCodeLocation?.startTag?.startOffset;
  if (
    typeof startOffset !== "number" ||
    (startOffset > 0 && html[startOffset - 1] !== "\n" && html[startOffset - 1] !== "\r") ||
    !lastEl.sourceCodeLocation?.endTag
  ) {
    return false;
  }
  if (!verifyDocumentRootBalance(html)) {
    return false;
  }
  const pKids = [...(lastEl.childNodes ?? [])];
  while (
    pKids.length > 0 &&
    pKids[pKids.length - 1].nodeName === "#text" &&
    isAsciiWhitespace(pKids[pKids.length - 1].value)
  ) {
    pKids.pop();
  }
  if (pKids.length === 0) {
    return false;
  }
  const lineParts = [];
  for (let i = pKids.length - 1; i >= 0; i--) {
    const child = pKids[i];
    if (child.nodeName === "br") {
      break;
    }
    if (child.nodeName !== "#text") {
      return false;
    }
    let value = child.value.replace(/\r\n?/g, "\n");
    if (lineParts.length === 0) {
      value = value.replace(/\n+$/, "");
    }
    const nl = value.lastIndexOf("\n");
    if (nl !== -1) {
      lineParts.push(value.slice(nl + 1));
      break;
    }
    lineParts.push(value);
  }
  const finalLine = lineParts.reverse().join("").replace(/[ \t]+$/, "");
  return finalLine === nonce;
};

const results = payload.items.map(({ body, marker }) => {
  if (typeof body !== "string" || typeof marker !== "string" || body.includes("\0")) {
    return false;
  }
  const tok = "K" + crypto.randomUUID().replaceAll("-", "");
  if (body.includes(tok)) {
    return false;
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
    return false;
  }
  const last = nodes[topIds[topIds.length - 1]];
  if (!last || last.kind !== "paragraph") {
    return false;
  }
  const lines = last.children.split("\n");
  while (lines.length > 0 && lines[lines.length - 1] === "") {
    lines.pop();
  }
  if (lines.length === 0 || lines[lines.length - 1] !== marker) {
    return false;
  }
  return verifyHtml(Bun.markdown.html(body, GFM), marker);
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


def _raw_final_marker(body: str) -> tuple[int, int, re.Match[str]] | None:
    # CommonMark §2.1 line endings (CRLF, bare CR, LF) and blank lines ([ \t]*).
    pos = len(body)
    while pos > 0:
        line_end = pos
        idx = pos - 1
        while idx >= 0 and body[idx] not in ("\n", "\r"):
            idx -= 1
        line_start = idx + 1
        raw_line = body[line_start:line_end]
        if raw_line.strip(" \t"):
            match = MARKER_RE.match(raw_line)
            if not match:
                return None
            return line_start, line_end, match
        if idx < 0:
            return None
        if body[idx] == "\n" and idx > 0 and body[idx - 1] == "\r":
            pos = idx - 1
        else:
            pos = idx
    return None


def _build_nonce_body(body: str, line_start: int, line_end: int) -> tuple[str, str]:
    while True:
        nonce = "KITEMARKER" + secrets.token_hex(16)
        if nonce not in body:
            return body[:line_start] + nonce + body[line_end:], nonce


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


def _resolve_parse5_entry() -> str:
    override = os.environ.get("KITE_PR_REVIEW_PARSE5")
    if override is not None:
        candidate = override.strip()
        if candidate and os.path.isfile(candidate):
            return str(Path(candidate).resolve())
        raise RuntimeError(f"Configured KITE_PR_REVIEW_PARSE5 does not exist: {override!r}")

    repo_root = Path(__file__).resolve().parent.parent
    local_entry = repo_root / "node_modules" / "parse5" / "dist" / "index.js"
    if local_entry.is_file():
        return str(local_entry)

    try:
        proc = subprocess.run(
            ["git", "-C", str(repo_root), "rev-parse", "--git-common-dir"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        proc = None
    if proc is not None and proc.returncode == 0:
        common_raw = proc.stdout.strip()
        if common_raw:
            common_dir = Path(common_raw)
            if not common_dir.is_absolute():
                common_dir = (repo_root / common_dir).resolve()
            else:
                common_dir = common_dir.resolve()
            shared_entry = common_dir.parent / "node_modules" / "parse5" / "dist" / "index.js"
            if shared_entry.is_file():
                return str(shared_entry)

    raise RuntimeError(
        "parse5 package is required to verify PR-REVIEW Markdown markers (run `bun install --frozen-lockfile`)"
    )


def _verify_markdown_markers(candidates: list[tuple[str, str]]) -> list[bool]:
    if not candidates:
        return []
    bun = _resolve_bun_binary()
    parse5_entry = _resolve_parse5_entry()
    payload = json.dumps(
        {
            "parse5Entry": parse5_entry,
            "items": [{"body": body, "marker": expected} for body, expected in candidates],
        }
    )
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
    if not isinstance(parsed, list) or len(parsed) != len(candidates) or not all(isinstance(v, bool) for v in parsed):
        raise RuntimeError("Unexpected result shape from Bun Markdown verifier")
    return parsed


def _final_marker_match(body: str) -> re.Match[str] | None:
    raw = _raw_final_marker(body)
    if raw is None:
        return None
    line_start, line_end, match = raw
    marked_body, nonce = _build_nonce_body(body, line_start, line_end)
    return match if _verify_markdown_markers([(marked_body, nonce)])[0] else None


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
        line_start, line_end, match = raw
        marked_body, nonce = _build_nonce_body(body, line_start, line_end)
        candidates.append((entry, marked_body, nonce, match))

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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    status_modes = parser.add_mutually_exclusive_group()
    status_modes.add_argument(
        "--post-pending",
        metavar="MESSAGE",
        help="post commit status state=pending for eligible open same-repo PR without invoking bun",
    )
    status_modes.add_argument(
        "--post-error",
        metavar="MESSAGE",
        help="post commit status state=error for eligible open same-repo PR without invoking bun",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="evaluate gate without posting a GitHub commit status",
    )
    args = parser.parse_args(argv)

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

    if args.post_pending is not None:
        description = args.post_pending.strip() or "Evaluating pr-review-gate"
        print(f"PR #{pr_number} ({head_sha[:7]}): pending — {description}")
        if not args.dry_run:
            _post_status(repo, head_sha, "pending", description, target_url)
        return 0

    if args.post_error is not None:
        description = args.post_error.strip() or "pr-review-gate workflow failed; check Actions log"
        print(f"PR #{pr_number} ({head_sha[:7]}): error — {description}")
        if not args.dry_run:
            _post_status(repo, head_sha, "error", description, target_url)
        return 0

    try:
        pr_author = str((pr.get("user") or {}).get("login") or "")
        reviews = gh_api_json(f"repos/{repo}/pulls/{pr_number}/reviews?per_page=100", paginate=True)
        comments = gh_api_json(f"repos/{repo}/issues/{pr_number}/comments?per_page=100", paginate=True)

        state, description = evaluate_gate(
            head_sha=head_sha,
            pr_author=pr_author,
            reviews=reviews,
            comments=comments,
        )
    except Exception as exc:
        err_desc = f"pr-review-gate error: {exc}"
        print(f"PR #{pr_number} ({head_sha[:7]}): error — {err_desc}", file=sys.stderr)
        if not args.dry_run:
            try:
                _post_status(repo, head_sha, "error", err_desc, target_url)
            except Exception as post_exc:
                print(f"Failed to post error status for {head_sha[:7]}: {post_exc}", file=sys.stderr)
        return 1

    print(f"PR #{pr_number} ({head_sha[:7]}): {state} — {description}")
    if not args.dry_run:
        _post_status(repo, head_sha, state, description, target_url)
    return 0


if __name__ == "__main__":
    sys.exit(main())
