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

A peer advertising `controlPlaneVersion: 2` supports independent submission and observation. Kite binds the parent automatically when the CLI or MCP runs within a verified session. Leave the parent unset in that workflow. External callers can supply a parent machine and a stable session ID. Use `--standalone` (MCP `standalone: true`) for an explicitly requested independent session.

Use `--peer NAME` or MCP `peer` to pin an execution host. Omit it to choose among peers discovered via `@kite/auth` (combining `peers.json` if present with built-in Tailscale online hosts by default) that have fresh capacity for the requested provider and allowed working directory. Omit `--provider` / `provider` (and `model` / `effort`) to use Kite's bundled runtime subtask defaults (`antigravity` `gemini-4-neon` `xhigh`); `codex` sessions default to `gpt-6.2-sol` `max`. Use the returned `peer` and `sessionId` for follow-up commands. Each nested delegation binds its immediate parent and makes its own placement decision. If placement is unavailable, use a known eligible peer explicitly.

```sh
kite acp spawn --peer mini --cwd /absolute/workspace/project \
  --label "Run checks" --write-lock --policy human_in_the_loop
kite acp send --peer mini --session CHILD_ID < task.txt
kite acp status --peer mini --session CHILD_ID
kite acp wait --target mini/CHILD_ID --timeout-ms 30000
kite acp read --peer mini --session CHILD_ID --turn TURN_ID
kite acp release --peer mini --session CHILD_ID
```

- `spawn` and `send` accept `--model`, `--effort`, and advertised Codex `--service-tier` values. `spawn --cwd` must be inside the executing host's configured `--workspace` roots (usually `/home/<user>/workspace` or a project subdirectory, not the home root). `send --attachment PATH` accepts a file already inside the executing host's allowed workspaces. `--wait-ms` waits up to 30 seconds for a reply.
- Use `send --session ID` to continue the same remote context. The prompt comes from stdin. For revision-pinned builds, pass `send --expected-revision SHA` and use a clean checkout on the executing host.
- Inspect or recover cross-machine sessions via `list`, `status`, and `read` instead of reading remote session files over SSH. `list` returns sessions sorted most-recently-updated first, supports `--query TEXT` (`query` in MCP) matching title/preview/cwd/label/role/ID, includes a short `preview` plus `inWorkspace` / `cwdExists` flags, and exposes read-only visibility into sessions outside `--workspace` or with removed worktrees (while writes/execution remain strictly confined to configured `--workspace` roots). Recover from uncertain creation with `list --parent-machine caller-host --parent-session PARENT_ID --label "Run checks"`, following any pagination cursor. Recover from uncertain submission with `status` and `read` before deciding whether to send again.
- `wait` accepts multiple `--target PEER/SESSION` arguments. Append `/REVISION` from `status` to wait past a previously observed state. `read` returns bounded public text and tool summaries with a truncation flag—including in-progress turns, crashed/incomplete turns, and multi-turn context via `--recent-turns N` (`recentTurns`, 1–16, oldest to newest with user prompts and replies). Check structured tool status and exit codes before reporting a build as successful.
- Monitor each child with `wait` or `status`. When it reports `waiting_question`, inspect `pendingInteraction.questions`. Answer from the task context when confident. If uncertain, ask in your own session first, then relay the decision. This repeats at each level of delegation. The user's Inbox receives the top-level question.
- Use `kite_session_answer` with `peer`, `sessionId`, `questionId` from the pending interaction and an `answers` array of strings in field order. For the CLI, pipe that JSON array to `kite acp answer --peer mini --session CHILD_ID --question QUESTION_ID`. Separate multiple selections for one field with newlines. Only the direct parent can use this tool. After uncertain delivery, inspect status before taking any further action. A peer must advertise `_kite/session/answer`.
- For `waiting_approval`, review `pendingInteraction.details` against the task and existing authorization. Decide within scope. If the decision is unclear or requires additional authority, ask in your own session and relay the result. Use `kite_session_decide` with the child's `peer`, `sessionId`, current `approvalId` and an offered one-time `decision` (`accept` or `decline`), or `kite acp decide --peer mini --session CHILD_ID --approval APPROVAL_ID --decision decline`. The gateway must advertise `_kite/session/decide`. Never replay an uncertain decision.
- For a locally verified Kite parent, Kite inspects the parent's authoritative active permission state on the calling host:
  - **Verified Turbo / Full-Auto parent** (Antigravity / Pi `tool_permission: "turbo"`, Ply `approval_mode: "bypass" | "auto"`, Codex live/per-turn `approvalPolicy: "never"`, or a verified `auto` / `isolated_auto` delegated parent): `spawn` defaults to `policy: "auto"` with `inheritedFromParent: true` unless a stricter `--policy` is explicitly passed. `auto` executes with the target provider's session-level auto approval mode without requiring a linked Git worktree while keeping `realpath` workspace containment and `writeLock` protection.
  - **Strict non-escalation**: ordinary manual-approval parents default to `human_in_the_loop`; `strict` parents stay `strict`; external parent references and `--standalone` sessions default to `strict` and never set `inheritedFromParent`. Non-auto/default parents, `strict` parents, standalone callers, and external callers are rejected if they request `policy: "auto"` on `spawn` or `submit` (`strict` parents are also rejected from `isolated_auto`).
  - Explicit `strict` uses `--allow-command` for exact commands in the session directory. For delegated sessions, `human_in_the_loop` sends manual reviews to the immediate parent. Only a standalone session using that policy requires a reachable Kite Node for user review. Child questions always go to the parent. An ordinary answer cannot authorize a command. `isolated_auto` still requires a verified linked Git worktree.
- Use `cancel` for an explicit interruption. `release` reclaims eligible idle owners while preserving history. `release --force-cancel` explicitly requests interruption before release.
- MCP exposes `kite_session_spawn`, `kite_session_send`, `kite_session_answer`, `kite_session_decide`, `kite_session_status`, `kite_session_read`, `kite_session_list`, `kite_session_wait_any`, `kite_session_cancel`, and `kite_session_release`.

A running, independently managed Linux ACP unit loads its adapter at startup. Schedule its refresh separately after its work has settled when an upgraded host still advertises an older ACP capability.
