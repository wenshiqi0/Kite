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
    board = home / "board.json"
    if method == "collections.list":
        data = [dict(id="example", name="app")]
        if scenario.startswith("daily"):
            data.append(dict(id="global",name="global"))
    elif method == "documents.list" and payload.get("collectionId") == "global":
        data = [json.loads(board.read_text())] if board.exists() else []
    elif method == "documents.list":
        data = [dict(id="doc", collectionId="example", title="Milestone",
                     updatedAt=now, publishedAt=now, text=(home / "goal").read_text())]
    elif method == "documents.info" and payload["id"] == "board":
        data = json.loads(board.read_text())
    elif method == "documents.info":
        assert payload["id"] == "doc"
        data = dict(id="doc", publishedAt=now, text=(home / "goal").read_text())
    elif method == "documents.drafts":
        data = []
    elif method in ("documents.create","documents.update") and payload["title"].startswith("全局待办"):
        if scenario == "daily_sync_error":
            sys.exit(1)
        if method == "documents.create":
            assert not board.exists()
        else:
            assert payload["id"] == "board" and payload["lastRevision"] == 1
        data = dict(payload,id="board",collectionId="global",url="/doc/board",publishedAt=now,revision=1)
        board.write_text(json.dumps(data))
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
    if scenario.startswith("daily"):
        brief = (home / ".local/state/kite/auto-dream/daily-brief.md").read_text()
        assert "--dangerously-skip-permissions" not in args and "--mode" in args
        assert "Existing Outline" not in brief and "app-goal" not in brief
        assert "previous-day" not in brief and "tomorrow" not in brief
        assert "KITE_TODOS_V1" in brief and "KITE_TODOS_V1" in args[-1]
        if scenario in ("daily_roll","daily_quiet"):
            prior = json.loads(brief.split("Open backlog to review: ")[1].splitlines()[0])
            assert "account for EACH prior id" in brief
            if scenario == "daily_roll":
                assert sorted(row["id"] for row in prior) == [1,2]
                assert "导入回归已通过" in brief
                rows = [dict(id=1,source="session:acp:other:codex:resolution",
                             ticket=None,quote="导入回归已通过",title="导入时缺少邮箱字段",
                             next="复验全部通过",status="done"),dict(id=2,status="keep")]
            else:
                assert [row["id"] for row in prior] == [2] and "导入时缺少邮箱字段" not in brief
                assert "导出重试未验证" in brief
                rows = [dict(id=2,status="keep")]
            print("KITE_TODOS_V1 " + json.dumps(rows))
            sys.exit(0)
        if scenario == "daily_seed":
            print("KITE_TODOS_V1 " + json.dumps([dict(id=None,source="session:acp:other:codex:item",
                ticket=None,quote=q,title=t,next=n,status="open",due=None) for q,t,n in [
                    ("导入时仍缺少邮箱字段","导入时缺少邮箱字段","补测空邮箱的导入结果"),
                    ("导出重试仍待复验","导出重试未验证","核对断网重试是否重复写入")
            ]]))
            sys.exit(0)
        if scenario == "daily_today":
            assert "A ticket is optional" in brief and "导入仍丢失邮箱字段" in brief
            print("KITE_TODOS_V1 " + json.dumps([dict(id=None,source="session:acp:other:codex:item",
                ticket=None,quote="导入仍丢失邮箱字段",title="导入缺少邮箱字段",next="复测空白邮箱的导入结果",
                status="verifying",due=None)]))
            sys.exit(0)
        if scenario == "daily_uniform_mtime":
            assert (
                "暂时先不修复，推进测试" in brief
                and "三端改造已完成" in brief
                and "[USER unverified-date]" in brief
                and "Legacy un-timestamped log" in brief
            )
            print("KITE_TODOS_V1 " + json.dumps([dict(
                id=None,
                source="session:acp:other:antigravity:item",
                ticket=None,
                quote="暂时先不修复，推进测试",
                title="编辑器联验与边界项裁决",
                next="推进三端真实联调",
                status="verifying",
                due=None,
                decision="边界热修暂不单独拆 PR，优先推进联调测试",
                milestone="三端改造已完成并同步测试环境",
                active_owner={"peer": "other", "session_id": "11111111222222223333333344444444", "label": "editor", "state": "idle"},
            )]))
            sys.exit(0)
        assert "Optional project follow-up" not in brief and "KITE_SCHEDULE_V1" not in args[-1]
        assert "ghp_secret" not in brief and "skip-me" not in brief
        print("Consolidated.")
        source = "session:acp:other:codex:item"
        assert source in brief
        if scenario == "daily_invalid":
            source = "untrusted"
        print("KITE_TODOS_V1 " + json.dumps([dict(id=None,source=source,
            ticket="https://github.com/org/app/pull/19",quote="导入时仍缺少邮箱字段",title="导入时缺少邮箱字段",next="补测空邮箱的导入结果",status="waiting",due=None)]))
        sys.exit(0)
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
if scenario.startswith("daily"):
    if option("peer") == "offline":
        sys.exit(1)
    assert option("peer") == "other"
    stamp = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=1)).strftime("%Y-%m-%dT05:00:00Z")
    if scenario == "daily_today":
        stamp = now[:10]+"T00:00:00Z"
    if args[1] == "list":
        assert "--include-archived" in args
        meta = dict(
            provider="antigravity" if scenario == "daily_uniform_mtime" else "codex",
            state="idle",
            machine="other",
        )
        def row(sid, **fields):
            return dict(sessionId=sid,updatedAt=stamp,
                        cwd="/workspace/one2x/another",_meta={"kite":dict(meta,**fields)})
        if scenario == "daily_quiet":
            emit(sessions=[])
        if scenario == "daily_roll":
            emit(sessions=[row("resolution")])
        if scenario == "daily_uniform_mtime":
            emit(sessions=[row("item")])
        emit(sessions=[row("item",archived=True),row("nested",parent={"sessionId":"parent"}),
                       row("self",role="kite-proactive"),row("active",state="working")])
    if args[1] == "read" and option("session") in ("active","nested"):
        if option("session") == "nested" and scenario == "daily_partial":
            emit(sessionId="nested",state="idle",turns=[dict(reply="复验后仍无法保存导入记录",updatedAt=stamp)])
        emit(sessionId="active",state="working",turns=[dict(user="skip-me",updatedAt=stamp,completed=False)])
    if scenario == "daily_roll":
        assert option("session") == "resolution"
        emit(sessionId="resolution",state="idle",turns=[dict(user="导入结果如何",reply="导入回归已通过",updatedAt=stamp)])
    assert args[1] == "read" and option("session") == "item"
    assert option("recent-turns") == "16" and "--no-tools" in args
    if scenario == "daily_uniform_mtime":
        # Legacy un-timestamped UUIDv4 turns sharing one file mtime.
        emit(sessionId="item", state="idle", turns=[
            dict(turnId="11111111-1111-4111-8111-111111111111", user="验收清单复核", reply="发现边界热修项", updatedAt=stamp),
            dict(turnId="22222222-2222-4222-8222-222222222222", user="记录一下，暂时先不修复，推进测试", reply="已记录边界项暂不热修，优先推进测试", updatedAt=stamp),
            dict(turnId="33333333-3333-4333-8333-333333333333", user="让客户端和服务端跟上", reply="三端改造已完成并同步测试环境", updatedAt=stamp),
        ])
    if scenario == "daily_today":
        emit(sessionId="item",state="idle",turns=[dict(user="复验这次修复",
             reply="导入仍丢失邮箱字段",updatedAt=stamp)])
    emit(sessionId="item",state="released",turns=[
        dict(user="previous-day",reply="other#2",updatedAt="2000-01-01T00:00:00Z"),
        dict(user="请查 https://github.com/org/app/pull/19",updatedAt=stamp,
             reply="导入时仍缺少邮箱字段，导出重试仍待复验 ghp_secret00000000000000000000000000000"),
        dict(user="tomorrow",reply="other#3",updatedAt="2100-01-01T00:00:00Z")])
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
