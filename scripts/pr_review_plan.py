#!/usr/bin/env python3
"""Preflight one Kite PR review. Never launches a model or writes to GitHub."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import sys

from pr_review_gate import gh_api_json, human_decisions, review_markers

REPO = "wenshiqi0/Kite"
REVIEW_MODEL = "gpt-6.3-astra"
REVIEW_EFFORT = "medium"
AUTO_ROUNDS = 2
UNCACHED_WARNING = 150_000
OUTPUT_WARNING = 10_000


def git(*args: str) -> str:
    return subprocess.check_output(["git", *args], text=True).strip()


def patch_id(base: str, head: str) -> str:
    # A match ignores whitespace and only requests verification. It never grants PASS.
    diff = subprocess.check_output([
        "git", "diff", "--no-ext-diff", "--no-textconv", "--binary", "-U0", base, head,
    ])
    result = subprocess.check_output(["git", "patch-id", "--stable"], input=diff)
    return result.split()[0].decode() if result else ""


def plan(
    pr: dict,
    reviews: list,
    comments: list,
    *,
    high_risk: bool,
    approved_round: str | None = None,
    repo: str = REPO,
) -> dict:
    if pr["state"] != "open" or pr["draft"]:
        return {"action": "wait", "reason": "closed or draft"}
    head_repo = ((pr.get("head") or {}).get("repo") or {}).get("full_name")
    if not head_repo or str(head_repo).lower() != repo.lower():
        return {"action": "wait", "reason": "not a same-repository PR"}
    head = pr["head"]["sha"]
    approved, changes = human_decisions(head, pr["user"]["login"], reviews)
    if changes:
        return {"action": "wait", "reason": "human changes requested"}
    if approved:
        return {"action": "stop", "reason": "human approval on current head"}
    markers = list(review_markers(reviews + comments))
    if any(m.round < 1 for m in markers):
        return {"action": "pause", "reason": "invalid previous round"}
    if any(m.head == head.lower() for m in markers):
        return {"action": "stop", "reason": "current head already reviewed"}
    number = max((m.round for m in markers), default=0) + 1
    if approved_round is not None and approved_round != f"{number}@{head}":
        return {"action": "pause", "reason": "one-off decision does not match next round and head"}
    if pr.get("mergeable") is False or pr.get("mergeable_state") == "dirty":
        return {"action": "wait", "reason": "merge conflict"}
    if git("rev-parse", "HEAD") != head:
        return {"action": "wait", "reason": "local HEAD differs from remote PR head"}

    # Use the PR's actual merge base, including for stacked branches.
    base = git("merge-base", pr["base"]["sha"], head)
    current = patch_id(base, head)
    if not current:
        return {"action": "wait", "reason": "empty diff"}
    result = {"base": base, "head": head, "scope": "full"}
    if markers:
        previous = max(reversed(markers), key=lambda m: (m.round, m.timestamp))
        old_head = git("rev-parse", "--verify", "--quiet", previous.head + "^{commit}")
        old_base = git("merge-base", previous.base, old_head)
        result.update(previous_head=old_head, previous_base=old_base)
        if current == patch_id(old_base, old_head) and not approved_round:
            return {
                **result,
                "scope": "equivalence",
                "action": "verify" if previous.verdict == "PASS" else "wait",
                "reason": "matching patch-id; check range-diff, raw changes and previous verdict",
                "round": previous.round,
                "previous_verdict": previous.verdict,
            }
        if number > AUTO_ROUNDS and not approved_round:
            return {"action": "pause", "reason": "automatic round limit", "round": previous.round, "head": head}
        result["scope"] = "delta" if base == old_base else "range-diff"
    return {
        **result,
        "action": "preview",
        "round": number,
        "model": REVIEW_MODEL,
        "effort": REVIEW_EFFORT,
        "high_risk": high_risk,
        "approved_round": approved_round,
        "warn_uncached_input": UNCACHED_WARNING,
        "warn_output": OUTPUT_WARNING,
    }


def claim(directory: Path, decision: dict) -> dict:
    if decision["action"] != "preview":
        raise ValueError("only a ready preview can be claimed")
    # Git's common directory is shared by all worktrees of this clone.
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"round-{decision['round']}.json"
    receipt = {**decision, "action": "dispatch", "claimed_at": datetime.now(timezone.utc).isoformat()}
    try:
        with path.open("x") as f:
            json.dump(receipt, f)
    except FileExistsError:
        return {"action": "pause", "reason": "round already claimed; reconcile the existing session"}
    return receipt


def record(directory: Path, args: argparse.Namespace) -> dict:
    receipt = json.loads((directory / f"round-{args.record}.json").read_text())
    usage = {
        "round": args.record,
        "head": receipt["head"],
        "requested_model": receipt["model"],
        "requested_effort": receipt["effort"],
        "actual_model": args.actual_model,
        "actual_effort": args.actual_effort,
        "uncached_input": args.uncached_input,
        "cached_input": args.cached_input,
        "output": args.output,
        "recorded_at": datetime.now(timezone.utc).isoformat(),
    }
    usage["warning"] = (
        (args.uncached_input is not None and args.uncached_input >= UNCACHED_WARNING)
        or (args.output is not None and args.output >= OUTPUT_WARNING)
    )
    # Usage receipts may report the model and effort separately or as a variant ID.
    effort_suffix = f"-{receipt['effort']}"
    base_model = receipt["model"].removesuffix(effort_suffix)
    model_ids = {base_model, base_model + effort_suffix}
    usage["selection_differs"] = (
        (args.actual_model is not None and args.actual_model not in model_ids)
        or (args.actual_effort is not None and args.actual_effort != receipt["effort"])
    )
    with (directory / f"usage-{args.record}.json").open("x") as f:
        json.dump(usage, f)
    return {"action": "recorded", **usage}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pr", type=int)
    parser.add_argument("--repo", default=REPO, help=f"GitHub owner/repo (default: {REPO})")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--claim", action="store_true", help="reserve after local checks and scope stabilization")
    modes.add_argument("--record", type=int, metavar="ROUND", help="save measured token counts; omit unknowns")
    parser.add_argument("--high-risk", action="store_true")
    parser.add_argument("--approved-round", metavar="N@HEAD", help="one extra review explicitly approved by the user")
    parser.add_argument("--actual-model")
    parser.add_argument("--actual-effort")
    parser.add_argument("--uncached-input", type=int)
    parser.add_argument("--cached-input", type=int)
    parser.add_argument("--output", type=int)
    args = parser.parse_args()
    if args.approved_round is not None and not args.claim:
        parser.error("--approved-round requires --claim")
    if args.pr < 1 or (args.record is not None and args.record < 1):
        parser.error("PR and round must be positive")
    directory = Path(git("rev-parse", "--git-common-dir")) / "kite-pr-review" / str(args.pr)
    counts = (args.uncached_input, args.cached_input, args.output)
    if args.record is not None:
        if args.high_risk or any(n is not None and n < 0 for n in counts):
            parser.error("--record only accepts nonnegative token counts")
        result = record(directory, args)
    else:
        if args.actual_model is not None or args.actual_effort is not None or any(n is not None for n in counts):
            parser.error("usage flags require --record ROUND")
        path = f"repos/{args.repo}/pulls/{args.pr}"
        pr = gh_api_json(path)
        reviews = gh_api_json(path + "/reviews?per_page=100", paginate=True)
        comments = gh_api_json(f"repos/{args.repo}/issues/{args.pr}/comments?per_page=100", paginate=True)
        result = plan(pr, reviews, comments, high_risk=args.high_risk, approved_round=args.approved_round, repo=args.repo)
        if args.claim and result["action"] == "preview":
            live = gh_api_json(path)
            if (
                live["state"] != "open"
                or live["draft"]
                or live.get("mergeable") is False
                or live.get("mergeable_state") == "dirty"
                or live["head"]["sha"] != pr["head"]["sha"]
                or live["base"]["sha"] != pr["base"]["sha"]
                or git("rev-parse", "HEAD") != result["head"]
            ):
                result = {"action": "wait", "reason": "PR changed during preflight"}
            elif git("status", "--porcelain"):
                result = {"action": "wait", "reason": "local worktree has uncommitted changes"}
            else:
                result = claim(directory, result)
    print(json.dumps(result))
    return 0 if result["action"] in ("preview", "dispatch", "recorded") else 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, subprocess.CalledProcessError, KeyError, ValueError, RuntimeError) as exc:
        print(f"Review preflight stopped: {exc}", file=sys.stderr)
        sys.exit(1)
