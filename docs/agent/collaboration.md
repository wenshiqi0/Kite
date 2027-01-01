# Cross-machine sessions and tasks

`kite acp` exposes existing Kite session owners through authenticated ACP v1 JSON-RPC at WebSocket `/acp`. This is the WebSocket profile of the active remote-transport RFD; HTTP/2/SSE and full history replay are not implemented. New network sessions use verified Codex, Ply, DSH, Antigravity and Pi providers. Use the Kite session ID to continue an existing conversation. Normal Kite history remains available through its host connection.

Use session control v2 for every new remote task, including short tasks. Use the `kite_session_*` MCP tools or the CLI below. If a peer lacks v2, report that its gateway needs updating. The deprecated `kite_remote_task` tool and `kite acp task` command are reserved for existing automation.

On a Linux executing machine, run in its existing systemd user hierarchy so agent resource admission remains enforced.

With **automatic mode** (`--auth auto`, the default when `--token-file` is not forcing token-only):

```sh
systemd-run --user --unit kite-acp --collect \
  kite acp serve --workspace /absolute/workspace --port 49940
```

`--auth auto` starts the loopback Bearer-token listener (creating a private token at `~/.config/kite/acp/token`) **and** automatically activates registered mesh auth providers from `@kite/auth` when available—by default enabling Tailscale keyless listening on the host's Tailscale WireGuard IP when `tailscaled` is running. Both local loopback callers and same-tailnet peers work out of the box.

With **Tailscale keyless mode** (`--auth tailscale`, pure mesh without a loopback token file):

```sh
systemd-run --user --unit kite-acp --collect \
  kite acp serve --auth tailscale --workspace /absolute/workspace --port 49940
```

`--auth tailscale` binds only this host's Tailscale WireGuard IP (default port `49940`) and verifies callers through the local `tailscaled` `WhoIs` socket (same tailnet user by default, or explicit `--allow-tailscale-login` / `--allow-tailscale-tag`), rejecting self-node loopback bypass. Calling machines on the same tailnet can target the Tailscale host name directly (for example `--peer wen-t10`) or omit `--peer` for automatic discovery via `@kite/auth` without `peers.json`, token files, or SSH port forwards. Optional short aliases in `~/.config/kite/acp/peers.json` need no secrets:

```json
{"peers":{"mini":{"auth":"tailscale","host":"wen-mini"},"t10":{"auth":"tailscale","host":"wen-t10"}}}
```

With **loopback + token mode** (`--auth token`, or when `--token-file` is passed without `--auth`):

```sh
systemd-run --user --unit kite-acp --collect \
  kite acp serve --auth token --workspace /absolute/workspace --port 49940
```

The endpoint binds loopback only and uses a private token at `~/.config/kite/acp/token`; keep tokens and provider credentials out of source, messages and logs. On macOS, run `kite acp serve` directly. Stop only the owned gateway service; disconnecting a client does not stop its model owner.

For loopback + token peers, create a private `~/.config/kite/acp/peers.json` and copy each endpoint token through an already trusted SSH connection:

```json
{"peers":{"mini":{"sshTarget":"wenshiqi@wen-mini","url":"ws://127.0.0.1:49940/acp","tokenFile":"/absolute/private/mini.token"}}}
```

Kite's peer client checks a nonce/HMAC endpoint proof before sending its Bearer token. Other ACP clients can use an authenticated WebSocket upgrade directly; ACP messages and IDs remain unchanged.

Use `kite acp proxy --peer mini` to attach another ACP client.

## Run a remote task

A peer advertising `controlPlaneVersion: 2` supports independent submission and observation.

- **Steps of the current task** go to child sessions. Leave `parent` unset. Kite binds the verified caller as the immediate parent. Monitor the children and summarize their results here.
- **Unrelated findings** stay out of this task and its children. Briefly explain the issue and impact, then offer to investigate in a separate top-level session. Prefer the provider's structured question tool. Wait for user approval before starting.
- **Explicitly requested or approved independent work** goes directly to `kite acp spawn --standalone` (MCP `kite_session_spawn` with `standalone: true`). Omit `parent`. The user can open the session in the main list, review requests and change permissions.

For independent work, omit provider, model, effort, policy and Turbo arguments unless the user requests an override. Kite uses the initiating client’s optional parameters for the active turn before choosing a peer. With no parameters, the usual defaults and caller permissions apply. Leave the model, effort and policy unset on subsequent sends to keep the session's choices. A launch title or label is provisional. The new session can summarize its goal, and a manual rename locks the title.

Pin a host with `--peer NAME` (MCP `peer`), or let Kite choose a discovered peer with fresh capacity for the provider and workspace. Each spawn chooses independently. If placement is unavailable, specify an eligible peer. Built-in defaults are `antigravity` `gemini-4-neon` `xhigh` or, for `codex`, `gpt-6.2-sol` `max`. Reuse the returned `peer` and `sessionId`.

```sh
kite acp spawn --peer mini --cwd /absolute/workspace/project \
  --label "Run checks" --write-lock
kite acp send --peer mini --session CHILD_ID < task.txt
kite acp status --peer mini --session CHILD_ID
kite acp wait --target mini/CHILD_ID --timeout-ms 30000
kite acp read --peer mini --session CHILD_ID --turn TURN_ID
kite acp release --peer mini --session CHILD_ID
```

- `spawn` and `send` accept `--model`, `--effort`, and advertised Codex `--service-tier` values. `spawn --cwd` must be inside the executing host's configured `--workspace` roots (usually `/home/<user>/workspace` or a project subdirectory, not the home root). `send --attachment PATH` accepts a file already inside the executing host's allowed workspaces. `--wait-ms` waits up to 30 seconds for a reply.
- Use `send --session ID` to continue the same remote context. The prompt comes from stdin. For revision-pinned builds, pass `send --expected-revision SHA` and use a clean checkout on the executing host.
- Inspect and recover via `list`, `status` and `read`. Never read remote session files over SSH. `list` shows recent updates first, with `preview`, `inWorkspace` and `cwdExists`. Sessions outside `--workspace` or with missing worktrees remain visible. Search title/preview/cwd/label/role/ID with `--query TEXT` (MCP `query`). After uncertain creation, check `list --label "Run checks"` across pages. Add `--parent-machine caller-host --parent-session PARENT_ID` only for children. After uncertain submission, check `status` and `read` before resending.
- `wait` accepts multiple `--target PEER/SESSION` arguments. Append `/REVISION` from `status` to wait past a previously observed state. `read` returns bounded public text and tool summaries with a truncation flag—including in-progress turns, crashed/incomplete turns, and multi-turn context via `--recent-turns N` (`recentTurns`, 1–16, oldest to newest with user prompts and replies). Check structured tool status and exit codes before reporting a build as successful.
- Monitor each child with `wait` or `status`. When it reports `waiting_question`, inspect `pendingInteraction.questions`. Answer from the task context when confident. If uncertain, ask in your own session first, then relay the decision. This repeats at each level of delegation. The user's Inbox receives the top-level question.
- Only the direct parent can use `kite_session_answer` with `peer`, `sessionId`, the pending `questionId` and an `answers` array of strings in field order. Pipe that JSON array to `kite acp answer --peer mini --session CHILD_ID --question QUESTION_ID`. Separate multiple selections with newlines. Answers cannot authorize commands. Check status after uncertain delivery. The peer must advertise `_kite/session/answer`.
- For `waiting_approval`, review `pendingInteraction.details` against the task and existing authorization. Decide within scope. If the decision is unclear or requires additional authority, ask in your own session and relay the result. Use `kite_session_decide` with the child's `peer`, `sessionId`, current `approvalId` and an offered one-time `decision` (`accept` or `decline`), or `kite acp decide --peer mini --session CHILD_ID --approval APPROVAL_ID --decision decline`. The gateway must advertise `_kite/session/decide`. Never replay an uncertain decision.
- Use `cancel` for an explicit interruption. `release` reclaims eligible idle owners while preserving history. `release --force-cancel` explicitly requests interruption before release.
- MCP exposes `kite_session_spawn`, `kite_session_send`, `kite_session_answer`, `kite_session_decide`, `kite_session_status`, `kite_session_read`, `kite_session_list`, `kite_session_wait_any`, `kite_session_cancel`, and `kite_session_release`.

## Permissions

Kite verifies the local caller via the managed session ID, the native Codex thread ID or the Codex MCP owner connection. Invalid, unmatched or archived identities fail even with `--standalone`. The caller's active permissions determine defaults for both children and standalone sessions.

- Verified Turbo / Full-Auto defaults to `auto` with `inheritedFromParent: true`. Selecting `human_in_the_loop`, `strict` or `isolated_auto` via `--policy` (MCP `policy`) omits that flag. `auto` keeps `realpath` and `writeLock` checks. Only `isolated_auto` requires a verified linked Git worktree.
- Manual callers default to `human_in_the_loop`. Child questions and approvals go to the immediate parent. Standalone requests go to the user's Inbox and require a reachable Kite Node on the execution host for manual review. The verified caller recorded as `spawnedBy` cannot `answer` or `decide` for them.
- External callers without a local binding can supply an external parent (machine and stable session ID) or use `--standalone` without `parent` or `spawnedBy`. External and `strict` callers default to `strict` and never inherit. Manual, external and `strict` callers cannot request `auto`. A `strict` caller also cannot request `isolated_auto`. Use `--allow-command` for exact commands in the session directory.
- On a standalone user turn in the Kite UI, `strict` changes to `human_in_the_loop`. The same applies to `auto` or `isolated_auto` only when the user explicitly selects manual approval. Both changes clear inheritance. Live UI permissions govern that turn and subsequent spawns. ACP `submit` cannot restore `auto` after a downgrade.

A running, independently managed Linux ACP unit loads its adapter at startup. Schedule its refresh separately after its work has settled when an upgraded host still advertises an older ACP capability.
