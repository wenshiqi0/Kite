#!/usr/bin/env python3
"""Offline CLI doubles. Each invocation uses a test's private HOME."""
import datetime
import json
import pathlib
import re
import subprocess
import sys

home = pathlib.Path.home()
binary = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
scenario = (home / "scenario").read_text()
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
repo, tree = home / "app", home / "wt"
session = "f" * 32


def emit(**value):
    print(json.dumps(value))
    sys.exit(0)


def option(name):
    return args[args.index("--" + name) + 1]


def git(*command, cwd=tree):
    return subprocess.check_output(["git", *command], cwd=cwd, text=True).strip()


def workspace():
    return dict(path=str(tree), linked=True, dirty=bool(git("status", "--porcelain")),
                branch=git("branch", "--show-current"), head_sha=git("rev-parse", "HEAD"))


if binary == "curl":
    payload = json.load(sys.stdin)
    method = args[-1].split("/")[-1]
    if method == "collections.list":
        data = [dict(id="example", name="app")]
    elif method == "documents.list":
        data = [dict(id="doc", collectionId="example", title="Milestone",
                     updatedAt=now, publishedAt=now, text=(home / "goal").read_text())]
    elif method == "documents.info":
        assert payload["id"] == "doc"
        data = dict(id="doc", publishedAt=now, text=(home / "goal").read_text())
    elif method == "documents.drafts":
        data = []
    elif method == "documents.create":
        if scenario == "sync_error":
            sys.exit(1)
        data = dict(id="index", publishedAt=now, updatedAt=now, **payload)
    else:
        raise ValueError(method)
    print(json.dumps(dict(data=data)))
    print("200", end="")
    sys.exit(0)

if binary == "agy":
    brief = (home / ".local/state/kite/auto-dream/current-prompt.md").read_text()
    assert "outline:app-goal" in brief
    assert "KITE_SCHEDULE_V1" in args[-1]
    print("Consolidated.")
    if scenario == "invalid":
        print("KITE_SCHEDULE_V1 [invalid]")
    else:
        key = "outline:app-goal"
        if scenario == "session":
            key = re.search(r'session:[^"]+:antigravity:request', brief).group(0)
        print("KITE_SCHEDULE_V1 " + json.dumps([dict(
            source=key, task="Add a greeting", verify="Check greeting contents", delay_minutes=0
        )]))
    sys.exit(0)

if binary == "systemctl":
    sys.exit(0)

assert binary == "kite"
if args == ["status"]:
    emit(machine="here")
if args == ["worktrees", "create"]:
    req = json.load(sys.stdin)
    assert req["repo_root"] == str(repo) and req["create_branch"]
    repo.mkdir()
    git("init", "-q", "-b", "main", cwd=repo)
    git("-c", "user.name=Test", "-c", "user.email=test@example.org",
        "commit", "--allow-empty", "-qm", "base", cwd=repo)
    git("worktree", "add", "-qb", req["branch"], str(tree), req["base_ref"], cwd=repo)
    emit(worktree=workspace())
if args[:2] == ["worktrees", "list"]:
    assert option("repo") == str(repo)
    emit(repos=[dict(repo_root=str(repo), worktrees=[workspace()])])

assert args[0] == "acp"
if args[1] == "list":
    if option("peer") == "other":
        if scenario == "offline":
            sys.exit(1)
        if "--cursor" not in args:
            emit(sessions=[{"_meta":{"kite":{"state":"working","parent":{"sessionId":"other"}}}}],
                 nextCursor="1")
        assert option("cursor") == "1"
        working = scenario == "busy" or (scenario == "return" and tree.exists())
        emit(sessions=[{"updatedAt":now if scenario == "recent" else "2025-10-10T03:00:00.000Z",
                        "_meta":{"kite":{"state":"working" if working else "idle"}}}])
    emit(sessions=[{"updatedAt":now,"_meta":{"kite":{"role":"kite-proactive","state":"working"}}}])

assert option("peer") == "local"
if args[1] == "spawn":
    assert "--standalone" in args and "--worktree-isolated" in args and "--write-lock" in args
    assert option("role") == "kite-proactive" and option("cwd") == str(tree)
    assert option("policy") == "isolated_auto"
    emit(peer="local", sessionId=session, _meta={"kite":{"machine":"here",
         "delegation":{"policy":"isolated_auto","worktreeIsolated":True,"writeLock":True}}})

assert option("session") == session
turns = sorted(home.glob("sent-*"))
turn = str(len(turns))
head = git("rev-parse", "HEAD")
if args[1] == "status":
    status = dict(sessionId=session, inWorkspace=True, cwdExists=True, writeLock=True,
                  gitBranch=git("branch", "--show-current"), worktree=str(tree), state="idle")
    if turns:
        if scenario == "question":
            status.update(activeTurnId=turn, state="waiting_question")
        else:
            status.update(lastTurnId=turn, lastTurnStatus="failed" if scenario == "failed" else "completed")
    emit(**status)
if args[1] == "send":
    assert option("expected-revision") == head and not git("status", "--porcelain")
    assert option("policy") == "isolated_auto"
    text = sys.stdin.read()
    assert text.startswith("<!-- KITE_AUTO_DREAM_RUN -->")
    (home / ("sent-" + turn)).write_text(text)
    if not turns:
        assert "FINAL_STEP" not in text and "KITE_READY" in text
        (tree / "hello").write_text("hello")
        git("add", "hello")
        git("-c", "user.name=Test", "-c", "user.email=test@example.org",
            "commit", "-qm", "greeting")
    else:
        assert len(turns) == 1 and "FINAL_STEP" in text and head in text
    if scenario == "lost":
        sys.exit(1)
    emit(sessionId=session, turnId=str(len(turns) + 1), state="working")
if args[1] == "read":
    assert option("turn") == turn
    cmd = "(test -f hello) && git rev-parse HEAD" if turn == "1" else "(test -s hello) && git rev-parse HEAD"
    assert cmd in turns[-1].read_text()
    rc = subprocess.run(["test", "-f", "hello"], cwd=tree).returncode
    emit(sessionId=session, turnId=turn, lastTurnStatus="completed", stopReason="end_turn",
         user=turns[-1].read_text() if scenario == "recover" else "different user turn",
         tools=[dict(type="commandExecution", command=cmd, status="completed",
                     exitCode=1 if scenario == "bad_check" else rc, output=head)],
         reply=("KITE_READY " if turn == "1" else "KITE_DONE ") + head)
raise ValueError(args)
