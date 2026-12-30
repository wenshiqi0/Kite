import {
  chmodSync,
  closeSync,
  constants,
  existsSync,
  lstatSync,
  openSync,
  readFileSync,
  unlinkSync,
} from "node:fs";
import { basename, dirname, isAbsolute, join } from "node:path";
import {
  admit,
  attachCoreTerminal,
  budgetCommand,
  cleanupFailedScope,
  descendants,
  type OwnerIdentity,
  type ProcessFact,
  proc,
  processTree,
  ready,
  reserveExisting,
  scopeName,
  setResourceHooks,
} from "@kite/platform";
import {
  array,
  check,
  integer,
  isChatProvider,
  isManagedProvider,
  type Json,
  json,
  type ObjectValue,
  object,
  optionalString,
  parse,
  reference as parseReference,
  SESSION_ID,
  type SessionHandoffOrigin,
  type SessionRecord,
  session,
  sessionHandoffOrigin,
  string,
  UUID,
} from "@kite/protocol";
import {
  acquireLock,
  acquireLockSync,
  atomic,
  atomicBytes,
  atomicBytesIfAbsent,
  entry,
  home,
  locked,
  lockedSharedSync,
  privateDir,
  processArgv,
  processContext,
  readJson,
  run,
  type StagedAtomicFile,
  same,
  selfCommand,
  sha256,
  sleep,
  stageAtomicBytes,
  startTicks,
  syncDirectory,
} from "@kite/runtime";
import type { RpcClient } from "@kite/runtime/rpc";
import {
  bridgeSocket,
  listening,
  optionalObject,
  requirePrivateSocket,
} from "@kite/runtime/socket";
import {
  assertAutoDelegationAuthorizedUnlocked,
  catalogRead,
  catalogRoot,
  catalogUnlocked,
  patchSessionWithRevision,
  reconcileStandaloneDelegationTransaction,
  registryKey,
  type StandaloneSideEffect,
  saveCatalogUnlocked,
  sessionDeleted,
  sessionLock,
  setSessionTitleSyncHook,
  stateDir,
} from "./catalog";
import { codexHistoryFiles, codexThread, setCodexArchived } from "./codex-storage";
import { harnessDirectory, harnessInfo, openHarness } from "./harness";
import { hcRequest } from "./herdr-core";
import { clearCallerBinding, codexConfigOverrides, kiteSystemPrompt } from "./kite-context";
import { sanitizedProxyEnv } from "./native/acp";
import { connectPaneRpc, resolvePaneEndpoint } from "./pane-transport";
import { sessionForUpdate } from "./retired-owner";
import { attachSubagents, codexSubagents } from "./subagents";
import {
  detectTerminalBackend,
  hcRawId,
  isDirectCodexHandle,
  isHerdrCoreHandle,
  isIdleShellProcessInfo,
  isValidOwnerHandle,
  killCoreTerminal,
  launchCoreCodexTerminal,
  rawTerminalRequest,
  runtimeAttachmentFromAgent,
} from "./terminal-backend";
import { websocketProxy, websocketRpc } from "./websocket";
export interface Registry extends OwnerIdentity {
  protocol: 1;
  socket: string;
  app_server?: { pid: number; start_ticks: string };
  last_open_ms?: number;
}

// The npm launcher remains the process group and resource owner. Pin its
// native listener once, before any thread or model tool can launch children.
export function registerCodexListener(owner: Registry): void {
  const candidates = processTree([owner.pid]).filter((child) => {
    if (child.ppid !== owner.pid || child.uid !== process.getuid?.()) return false;
    try {
      const argv = processArgv(child.pid);
      const listen = argv.indexOf("--listen");
      return (
        argv.includes("app-server") && listen > 0 && argv[listen + 1] === `unix://${owner.socket}`
      );
    } catch {
      return false;
    }
  });
  check(candidates.length <= 1, "ambiguous Codex app-server listener");
  const server = candidates[0];
  if (server) owner.app_server = { pid: server.pid, start_ticks: server.started };
}

export function verifyCodexMcpOwner(pane: string, socket: string): void {
  const owner = readRegistry(pane);
  const server = owner.app_server ?? owner;
  check(server.pid === process.ppid && owner.socket === socket, "Codex MCP owner mismatch");
  if (owner.app_server) {
    const live = proc(server.pid);
    check(
      live.ppid === owner.pid &&
        live.started === server.start_ticks &&
        live.uid === process.getuid?.(),
      "Codex MCP listener changed",
    );
  }
}
export function paneKey(pane: string): string {
  check(isValidOwnerHandle(pane), "invalid pane ID");
  return registryKey(pane);
}
export const registryPath = (pane: string) => join(stateDir(), `${paneKey(pane)}.json`);
export const ownerLock = (pane: string) => join(stateDir(), `${paneKey(pane)}.lock`);
export function readRegistry(pane: string): Registry {
  const row = object(readJson(registryPath(pane))),
    pid = Number(row.pid),
    ticks = string(row.start_ticks),
    socket = string(row.socket);
  check(row.protocol === 1 && row.pane === pane, "backend protocol mismatch");
  check(startTicks(pid) === ticks, "backend process changed");
  const args = processArgv(pid);
  check(
    args.includes("app-server") && args.includes(`unix://${socket}`),
    "backend identity mismatch",
  );
  requirePrivateSocket(socket);
  return {
    ...row,
    protocol: 1,
    pane,
    pid,
    start_ticks: ticks,
    socket,
    ...(row.last_open_ms === undefined ? {} : { last_open_ms: integer(row.last_open_ms) }),
    ...(row.budget_unit === undefined ? {} : { budget_unit: string(row.budget_unit) }),
  };
}
export function codexAgentStatus(status: ObjectValue, current: unknown): string | undefined {
  const type = optionalString(status.type);
  if (type === "active") {
    const flags = Array.isArray(status.activeFlags) ? status.activeFlags : [];
    return flags.includes("waitingOnApproval") || flags.includes("waitingOnUserInput")
      ? "blocked"
      : "working";
  }
  if (type === "idle") return current === "done" ? "done" : "idle";
  if (type === "systemError") return "failed";
  return undefined;
}

/** Reconcile Kite-managed Codex pane identity and status against the authoritative owner. */
export async function reconcileAgentSessions(
  agents: ObjectValue[],
  loadedThreads?: (pane: string) => Promise<string[] | undefined>,
  readThreadStatus?: (pane: string, thread: string) => Promise<ObjectValue | undefined>,
): Promise<ObjectValue[]> {
  return Promise.all(
    agents.map(async (agent) => {
      if (
        agent.agent !== "codex" ||
        typeof agent.pane_id !== "string" ||
        !isValidOwnerHandle(agent.pane_id)
      )
        return agent;
      const pane = agent.pane_id;
      const reference = agent.agent_session ? object(agent.agent_session) : undefined,
        reported = reference?.agent === "codex" && reference.kind === "id" ? reference.value : null;
      const resolveThread = (loaded: string[]) =>
        typeof reported === "string" && loaded.includes(reported)
          ? reported
          : loaded.length === 1
            ? loaded[0]
            : undefined;
      let loaded: string[] | undefined;
      let thread: string | undefined;
      let status: ObjectValue | undefined;
      if (loadedThreads) {
        try {
          loaded = await loadedThreads(pane);
        } catch {
          // Keep the terminal, but do not attach an unverified child's history or input.
          return { ...agent, agent_session: null, interactive_ready: false };
        }
        if (loaded === undefined) return agent; // External, non-managed Codex terminal.
        thread = resolveThread(loaded);
        if (thread && readThreadStatus) {
          try {
            status = await readThreadStatus(pane, thread);
          } catch {
            /* preserve reported terminal status when owner status read fails */
          }
        }
      } else {
        if (!existsSync(registryPath(pane))) return agent; // External, non-managed Codex terminal.
        try {
          readRegistry(pane);
          ({ loaded, thread, status } = await withBackendRpc(pane, 2000, async (rpc) => {
            const loadedList = array(
              object(await rpc.call("thread/loaded/list", {}, 2000)).data,
            ).map(string);
            const activeThread = resolveThread(loadedList);
            let threadStatus: ObjectValue | undefined;
            if (activeThread) {
              try {
                const read = object(
                  object(
                    await rpc.call(
                      "thread/read",
                      { threadId: activeThread, includeTurns: false },
                      2000,
                    ),
                  ).thread,
                );
                if (read.id === activeThread && read.status) threadStatus = object(read.status);
              } catch {
                /* preserve reported terminal status when owner status read fails */
              }
            }
            return { loaded: loadedList, thread: activeThread, status: threadStatus };
          }));
        } catch {
          // Keep the terminal, but do not attach an unverified child's history or input.
          return { ...agent, agent_session: null, interactive_ready: false };
        }
      }
      if (!thread) {
        const idleUnloaded =
          loaded.length === 0 &&
          !agent.launch_pending &&
          ["working", "blocked"].includes(String(agent.agent_status));
        return {
          ...agent,
          agent_session: null,
          interactive_ready: false,
          ...(idleUnloaded ? { agent_status: "idle" } : {}),
        };
      }
      const reconciled = status ? codexAgentStatus(status, agent.agent_status) : undefined;
      return {
        ...agent,
        ...(reconciled ? { agent_status: reconciled } : {}),
        agent_session: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
      };
    }),
  );
}

/** Preserve native RPC identities/errors and reconcile only successful agent discovery. */
export async function terminalRequest(binary: string, request: ObjectValue): Promise<ObjectValue> {
  const response = await rawTerminalRequest(binary, request);
  if (request.method === "agent.list" && !response.error && response.result) {
    const result = object(response.result);
    return {
      ...response,
      result: {
        ...result,
        agents: await attachSubagents(
          await reconcileAgentSessions(array(result.agents).map(object)),
          async (pane, thread) => {
            if (!existsSync(registryPath(pane))) return undefined;
            readRegistry(pane);
            return codexSubagents(thread, (method, params) =>
              backendRpc(pane, method, params, 2000),
            );
          },
        ),
      },
    };
  }
  return response;
}

export async function api(binary: string, method: string, params: Json): Promise<ObjectValue> {
  const result = await terminalRequest(binary, { id: "kite-backend", method, params });
  if (result.error) throw new Error(`terminal API: ${JSON.stringify(result.error)}`);
  return object(result.result);
}
function useLinuxResourceBudget(): boolean {
  return process.platform === "linux" && process.env.KITE_AGENT_RESOURCE_CONTROL !== "0";
}

function deterministicSessionUuid(id: string): string {
  const digest = sha256(id);
  return [
    digest.slice(0, 8),
    digest.slice(8, 12),
    digest.slice(12, 16),
    digest.slice(16, 20),
    digest.slice(20, 32),
  ].join("-");
}

// Enter the Core shell's resource scope before the foreground client starts.
export function budgetedCodexCommand(
  pane: string,
  binary: string,
  launch: string[],
  options?: { delegateScope?: boolean },
): string[] {
  if (detectTerminalBackend(binary) === "herdr_core" && isHerdrCoreHandle(pane)) {
    return selfCommand(
      "resources",
      "exec-agent",
      "--pane",
      pane,
      "--terminal-path",
      binary,
      "--",
      ...launch,
    );
  }
  return budgetCommand(pane, launch, options);
}

interface EnsureOptions {
  delegateScope?: boolean;
  register?: boolean;
  socketKey?: string;
}

async function ensureWithStatus(
  pane: string,
  binary: string,
  explicitCwd?: string,
  options?: EnsureOptions,
): Promise<{ info: Registry; spawned: boolean }> {
  const register = options?.register !== false;
  if (register) {
    try {
      return { info: readRegistry(pane), spawned: false };
    } catch {
      /* inspect under lease */
    }
  }
  return locked(ownerLock(pane), async () => {
    if (register) {
      try {
        return { info: readRegistry(pane), spawned: false };
      } catch {
        /* stale registry */
      }
    }
    const version = (await run(["codex", "--version"], { timeout: 10000 })).stdout.toString(),
      match = /(\d+)\.(\d+)\.(\d+)/.exec(version);
    const minimum = process.platform === "darwin" ? 166 : 164;
    check(
      match && (Number(match[1]) > 0 || Number(match[2]) >= minimum),
      `Codex 0.${minimum}.0 or newer is required`,
    );
    const backendKind = detectTerminalBackend(binary);
    const env: NodeJS.ProcessEnv = {
      ...sanitizedProxyEnv(process.env),
      KITE_HOST_BACKEND_PATH: entry(),
    };
    for (const name of Object.keys(env)) {
      if (name.startsWith("HERDR_") || name.startsWith("HC_")) delete env[name];
    }
    clearCallerBinding(env);
    let resolvedCwd =
      explicitCwd && isAbsolute(explicitCwd) && existsSync(explicitCwd) ? explicitCwd : undefined;
    if (!resolvedCwd && backendKind === "herdr_core" && isHerdrCoreHandle(pane)) {
      try {
        const info = object(
          (await api(binary, "pane.process_info", { pane_id: pane })).process_info,
        );
        const reportedCwd = optionalString(info.cwd);
        if (reportedCwd && isAbsolute(reportedCwd) && existsSync(reportedCwd)) {
          resolvedCwd = reportedCwd;
        } else if (Number(info.shell_pid) > 1) {
          resolvedCwd = processContext(Number(info.shell_pid)).cwd;
        }
      } catch {
        /* fallback to catalog cwd or home */
      }
    }
    if (!resolvedCwd) {
      try {
        const found = (await catalogRead()).sessions.find((r) => r.pane_id === pane);
        if (found?.cwd && isAbsolute(found.cwd) && existsSync(found.cwd)) {
          resolvedCwd = found.cwd;
        }
      } catch {
        /* fallback to home */
      }
    }
    const cwd = resolvedCwd ?? home();
    const key = options?.socketKey ?? paneKey(pane);
    const runtime = `/run/user/${process.getuid?.()}`,
      root = privateDir(join(existsSync(runtime) ? runtime : stateDir(), "kite")),
      socket = join(root, `codex-${key}.sock`);
    check(!(await listening(socket)), "unregistered live backend; inspect before retrying");
    const fd = openSync(
      join(stateDir(), `${key}.log`),
      constants.O_WRONLY | constants.O_CREAT | constants.O_APPEND,
      0o600,
    );
    const launch = [
      "codex",
      "-c",
      "check_for_update_on_startup=false",
      ...codexConfigOverrides(env, undefined, undefined, undefined, cwd, socket),
      "app-server",
      "--listen",
      `unix://${socket}`,
    ];
    const budgeted = useLinuxResourceBudget();
    const command = budgeted
      ? budgetedCodexCommand(
          pane,
          binary,
          launch,
          options?.delegateScope ? { delegateScope: true } : undefined,
        )
      : launch;
    let child: Bun.Subprocess;
    try {
      child = Bun.spawn(command, {
        stdin: "ignore",
        stdout: fd,
        stderr: fd,
        env,
        cwd,
        detached: true,
      });
      child.unref();
    } finally {
      closeSync(fd);
    }
    const ticks = startTicks(child.pid);
    check(ticks, "backend process exited");
    const info: Registry = {
      protocol: 1,
      pane,
      socket,
      pid: child.pid,
      start_ticks: ticks,
      last_open_ms: Date.now(),
      ...(budgeted ? { budget_unit: scopeName(pane, child.pid, ticks) } : {}),
    };
    const deadline = performance.now() + 10_000;
    let pollDelay = 10;
    while (performance.now() < deadline) {
      check(child.exitCode === null, "Codex backend exited; inspect private host log");
      if (await listening(socket)) {
        chmodSync(socket, 0o600);
        try {
          registerCodexListener(info);
        } catch (error) {
          await rollbackFreshCodexOwner(info);
          throw error;
        }
        if (register) {
          atomic(registryPath(pane), info);
          return { info: readRegistry(pane), spawned: true };
        }
        check(startTicks(info.pid) === info.start_ticks, "backend process changed");
        requirePrivateSocket(socket);
        return { info, spawned: true };
      }
      await sleep(pollDelay);
      pollDelay = Math.min(40, pollDelay * 2);
    }
    child.kill();
    if (info.budget_unit) await cleanupFailedScope(info.budget_unit);
    throw new Error("Codex backend startup timed out");
  });
}

export async function ensure(
  pane: string,
  binary: string,
  explicitCwd?: string,
): Promise<Registry> {
  return (await ensureWithStatus(pane, binary, explicitCwd)).info;
}
export async function backendRpc(
  pane: string,
  method: string,
  params: Json,
  timeout = 10000,
): Promise<Json> {
  return withBackendRpc(pane, timeout, (rpc) => rpc.call(method, params, timeout));
}

async function withSocketRpc<T>(
  socket: string,
  timeout: number,
  run: (rpc: RpcClient) => Promise<T>,
): Promise<T> {
  const rpc = websocketRpc(socket);
  try {
    await rpc.call(
      "initialize",
      { clientInfo: { name: "kite-host", version: "1" }, capabilities: { experimentalApi: true } },
      timeout,
    );
    rpc.write({ method: "initialized" });
    return await run(rpc);
  } finally {
    rpc.close();
  }
}

async function withBackendRpc<T>(
  pane: string,
  timeout: number,
  run: (rpc: RpcClient) => Promise<T>,
): Promise<T> {
  const rpc = connectPaneRpc(pane);
  try {
    await rpc.call(
      "initialize",
      { clientInfo: { name: "kite-host", version: "1" }, capabilities: { experimentalApi: true } },
      timeout,
    );
    rpc.write({ method: "initialized" });
    return await run(rpc);
  } finally {
    rpc.close();
  }
}

function codexParentThreadId(thread: ObjectValue): string | undefined {
  const direct = optionalString(thread.parentThreadId);
  if (UUID.test(direct)) return direct;
  const source =
    thread.source && typeof thread.source === "object" && !Array.isArray(thread.source)
      ? object(thread.source)
      : {};
  const sub =
    source.subAgent && typeof source.subAgent === "object" && !Array.isArray(source.subAgent)
      ? object(source.subAgent)
      : {};
  const spawn =
    sub.thread_spawn && typeof sub.thread_spawn === "object" && !Array.isArray(sub.thread_spawn)
      ? object(sub.thread_spawn)
      : {};
  const spawnParent = optionalString(spawn.parent_thread_id);
  return UUID.test(spawnParent) ? spawnParent : undefined;
}

/** Resolve a Codex-launched MCP server only after the owner has loaded a thread.
 * When subagent threads are also loaded in the same app-server, resolve the single
 * root thread whose descendants account for the remaining loaded threads.
 * Never infer an identity from cwd, the last active session, or tool arguments. */
export async function codexMcpThread(socket: string): Promise<string> {
  const args = processArgv(process.ppid);
  check(
    isAbsolute(socket) && args.includes("app-server") && args.includes(`unix://${socket}`),
    "Codex MCP parent does not own the configured socket",
  );
  requirePrivateSocket(socket);
  return withSocketRpc(socket, 2_500, async (rpc) => {
    const threads: string[] = [];
    let cursor: string | null = null;
    const seenCursors = new Set<string>();
    for (let page = 0; page < 4; page++) {
      const loaded = object(
        await rpc.call("thread/loaded/list", cursor ? { limit: 32, cursor } : { limit: 32 }, 2_000),
      );
      for (const id of array(loaded.data).map(string)) {
        if (!threads.includes(id)) threads.push(id);
      }
      check(threads.length <= 64, "Expected one loaded Codex MCP thread");
      cursor = typeof loaded.nextCursor === "string" ? loaded.nextCursor : null;
      if (!cursor) break;
      check(!seenCursors.has(cursor), "Expected one loaded Codex MCP thread");
      seenCursors.add(cursor);
    }
    check(threads.length > 0 && cursor === null, "Expected one loaded Codex MCP thread");
    if (threads.length === 1) return string(threads[0]);

    const loadedSet = new Set(threads);
    const parents = new Map<string, string | undefined>();
    for (const threadId of threads) {
      let threadObj: ObjectValue;
      try {
        threadObj = object(
          object(await rpc.call("thread/read", { threadId, includeTurns: false }, 2_000)).thread,
        );
      } catch {
        check(false, "Expected one loaded Codex MCP thread");
      }
      parents.set(threadId, codexParentThreadId(threadObj));
    }
    const roots = threads.filter((id) => !parents.get(id));
    check(roots.length === 1, "Expected one loaded Codex MCP thread");
    const root = string(roots[0]);
    for (const threadId of threads) {
      if (threadId === root) continue;
      let current: string | undefined = parents.get(threadId);
      const visited = new Set<string>([threadId]);
      let reachesRoot = false;
      while (current && !visited.has(current)) {
        if (current === root) {
          reachesRoot = true;
          break;
        }
        visited.add(current);
        current = loadedSet.has(current) ? parents.get(current) : undefined;
      }
      check(reachesRoot, "Expected one loaded Codex MCP thread");
    }
    return root;
  });
}

/** Sync an accepted/renamed Kite session title back to a live Codex owner thread. */
export async function syncCodexThreadName(record: SessionRecord, title: string): Promise<void> {
  if (record.provider !== "codex" || !record.pane_id || !title) return;
  const threadId = codexThread(record);
  if (!threadId || !existsSync(registryPath(record.pane_id))) return;
  try {
    await backendRpc(record.pane_id, "thread/name/set", { threadId, name: title }, 3_000);
  } catch {
    /* best-effort sync: offline or stopped Codex owner is non-fatal */
  }
}

setSessionTitleSyncHook(syncCodexThreadName);

async function createOwnedThreadOnSocket(
  socket: string,
  cwd: string,
  title: string,
): Promise<string> {
  return withSocketRpc(socket, 25_000, async (rpc) => {
    // The composer fetches account usage in the background. Starting a thread
    // must not wait for a separate network request to the account service.
    const thread = string(
      object(
        object(
          await rpc.call(
            "thread/start",
            {
              cwd,
              historyMode: "legacy",
              serviceName: "kite",
              developerInstructions: kiteSystemPrompt({ cwd }),
            },
            20_000,
          ),
        ).thread,
      ).id,
    );
    check(UUID.test(thread), "invalid new Codex thread identity");
    // Naming persists an otherwise empty legacy rollout. Keep the creating
    // connection alive until this succeeds so the foreground client can resume it immediately.
    await rpc.call("thread/name/set", { threadId: thread, name: title || "Kite" }, 10_000);
    const saved = object(
      object(await rpc.call("thread/read", { threadId: thread, includeTurns: false }, 10_000))
        .thread,
    );
    check(
      saved.id === thread && typeof saved.path === "string",
      "new Codex thread was not persisted",
    );
    return thread;
  });
}

async function ensureThreadLoadedOnSocket(socket: string, thread: string): Promise<string> {
  return withSocketRpc(socket, 20_000, async (rpc) => {
    const loaded = array(object(await rpc.call("thread/loaded/list", {}, 10_000)).data).map(string);
    if (loaded.includes(thread)) {
      const read = object(
        object(await rpc.call("thread/read", { threadId: thread, includeTurns: false }, 10_000))
          .thread,
      );
      check(read.id === thread, "loaded Codex thread identity mismatch");
      return (read.status ? codexAgentStatus(object(read.status), "idle") : undefined) ?? "idle";
    }
    // Pass only threadId + excludeTurns so saved thread settings (cwd/model/sandbox/approval)
    // remain untouched; foreground `codex --remote resume` attaches cleanly to the loaded thread.
    const resumed = object(
      object(await rpc.call("thread/resume", { threadId: thread, excludeTurns: true }, 15_000))
        .thread,
    );
    check(resumed.id === thread, "resumed Codex thread identity mismatch");
    return (
      (resumed.status ? codexAgentStatus(object(resumed.status), "idle") : undefined) ?? "idle"
    );
  });
}

async function rollbackFreshCodexOwner(info: Registry, registeredPane?: string): Promise<void> {
  await ready(info);
  if (info.budget_unit) await cleanupFailedScope(info.budget_unit);
  if (startTicks(info.pid) === info.start_ticks) {
    try {
      process.kill(-info.pid, "SIGTERM");
    } catch {
      try {
        process.kill(info.pid, "SIGTERM");
      } catch {
        /* already exited */
      }
    }
    const deadline = Date.now() + 1500;
    while (startTicks(info.pid) === info.start_ticks && Date.now() < deadline) await sleep(25);
    if (startTicks(info.pid) === info.start_ticks) {
      try {
        process.kill(-info.pid, "SIGKILL");
      } catch {
        try {
          process.kill(info.pid, "SIGKILL");
        } catch {
          /* already exited */
        }
      }
    }
  }
  try {
    unlinkSync(info.socket);
  } catch {
    /* best-effort socket cleanup */
  }
  if (registeredPane) {
    try {
      const current = object(readJson(registryPath(registeredPane)));
      if (Number(current.pid) === info.pid && current.start_ticks === info.start_ticks) {
        unlinkSync(registryPath(registeredPane));
      }
    } catch {
      /* best-effort registry cleanup */
    }
  }
}

async function inspectCoreTerminalPid(
  binary: string,
  pane: string,
  initialPid?: number,
): Promise<number> {
  if (initialPid !== undefined && Number.isSafeInteger(initialPid) && initialPid > 1) {
    return initialPid;
  }
  for (let i = 0; i < 20; i++) {
    try {
      const info = object((await api(binary, "pane.process_info", { pane_id: pane })).process_info);
      const pid = Number(info.shell_pid);
      if (Number.isSafeInteger(pid) && pid > 1) return pid;
    } catch (error) {
      if (i >= 19) throw error;
    }
    await sleep(25);
  }
  throw new Error("Core terminal PID unavailable for resource scope attachment");
}
export async function reportSessionBinding(
  pane: string,
  binary: string,
  thread: string,
  agent: "codex" | "claude" = "codex",
): Promise<void> {
  if (isDirectCodexHandle(pane)) return;
  check(
    detectTerminalBackend(binary) === "herdr_core" && thread.length > 0,
    "missing Core session identity",
  );
  const terminal = hcRawId(pane);
  const labels = { kite_agent: agent, kite_session_id: thread };
  const result = await hcRequest(binary, "terminal.label", { terminal, labels });
  const applied = object(result.labels);
  check(
    result.address === terminal &&
      applied.kite_agent === agent &&
      applied.kite_session_id === thread,
    "Core did not apply the verified session binding",
  );
}
export async function bind(pane: string, binary: string, expected?: string): Promise<Json> {
  const threads = array(object(await backendRpc(pane, "thread/loaded/list", {})).data).map(string);
  let thread: string;
  if (expected) {
    check(threads.includes(expected), "expected pane-owned Codex thread is not loaded");
    thread = expected;
  } else {
    check(threads.length === 1, "expected exactly one pane-owned Codex thread");
    thread = string(threads[0]);
  }
  await reportSessionBinding(pane, binary, thread);
  await ready(readRegistry(pane));
  return { thread };
}
export function sameReference(agent: ObjectValue, record: SessionRecord): boolean {
  if (!record.reference || record.reference.agent !== record.provider) return false;
  const raw = agent.agent_session;
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return false;
  try {
    const agentRef = parseReference(raw);
    return same(agentRef, record.reference);
  } catch {
    return false;
  }
}
export async function noteSessionOpen(pane: string): Promise<void> {
  if (!existsSync(registryPath(pane))) return;
  await locked(ownerLock(pane), () => {
    const owner = readRegistry(pane);
    atomic(registryPath(pane), { ...owner, last_open_ms: Date.now() });
  });
}
const CODEX_APPROVAL_POLICIES = new Set(["never", "on-request", "untrusted", "on-failure"]);
export const codexPermissionsLock = () => join(stateDir(), "permissions.lock");
export function codexPermissionPath(threadId: string): string {
  check(UUID.test(threadId), "invalid Codex thread ID");
  return join(privateDir(join(stateDir(), "permissions")), `${threadId}.json`);
}

type PreviousPermState =
  | { kind: "absent" }
  | { kind: "non_regular" }
  | { kind: "file"; bytes: Buffer };

function snapshotPermissionFile(path: string): PreviousPermState {
  let info: ReturnType<typeof lstatSync>;
  try {
    info = lstatSync(path);
  } catch (error) {
    if ((error as NodeJS.ErrnoException)?.code === "ENOENT") return { kind: "absent" };
    throw error;
  }
  if (!info.isFile()) return { kind: "non_regular" };
  return { kind: "file", bytes: readFileSync(path) };
}

function createCodexPermissionOp(
  pane: string,
  threadId: string,
  approvalPolicy: string | undefined,
  syncDir: (dirPath: string) => void = syncDirectory,
) {
  let staged: StagedAtomicFile | undefined;
  let targetPath: string | undefined;
  let clearPath: string | undefined;
  let previous: PreviousPermState | undefined;
  let removed = false;
  return {
    stage() {
      if (!UUID.test(threadId)) return;
      const path = codexPermissionPath(threadId);
      previous = snapshotPermissionFile(path);
      if (!approvalPolicy || approvalPolicy === "default") {
        clearPath = path;
        return;
      }
      if (!CODEX_APPROVAL_POLICIES.has(approvalPolicy)) return;
      const owner = readRegistry(pane);
      const payload = Buffer.from(
        JSON.stringify({
          protocol: 1,
          pane,
          pid: owner.pid,
          start_ticks: owner.start_ticks,
          thread_id: threadId,
          approval_policy: approvalPolicy,
          updated_ms: Date.now(),
        }),
      );
      targetPath = path;
      staged = stageAtomicBytes(path, payload, syncDir);
    },
    commit() {
      if (staged) {
        staged.commit();
      } else if (clearPath) {
        try {
          unlinkSync(clearPath);
          removed = true;
        } catch (error) {
          if ((error as NodeJS.ErrnoException)?.code === "ENOENT") return;
          throw error;
        }
        syncDir(dirname(clearPath));
      }
    },
    rollback() {
      if (staged?.matchesTarget() && targetPath) {
        if (previous?.kind === "file") {
          try {
            atomicBytes(targetPath, previous.bytes);
          } catch {
            /* rename runs before dir fsync; preserve original error */
          }
        } else {
          try {
            unlinkSync(targetPath);
            syncDirectory(dirname(targetPath));
          } catch {
            /* preserve original error */
          }
        }
      } else if (removed && clearPath && previous?.kind === "file") {
        try {
          atomicBytesIfAbsent(clearPath, previous.bytes);
        } catch {
          /* link runs before dir fsync; preserve original error */
        }
      }
    },
    cleanup() {
      staged?.cleanup();
    },
  };
}

export function recordCodexTurnApprovalPolicy(
  pane: string,
  threadId: string,
  approvalPolicy?: string,
  options?: { lockTimeoutMs?: number; syncDir?: (dirPath: string) => void },
): void {
  if (!UUID.test(threadId)) return;
  const recognized =
    !approvalPolicy || approvalPolicy === "default" || CODEX_APPROVAL_POLICIES.has(approvalPolicy);
  if (!recognized) return;
  const catalogFile = join(home(), ".local/share/kite/sessions.json");
  // Strict global lock order: `sessions.lock` -> `permissions.lock`.
  // When an ACP/non-UI turn requests `never`, re-verify the live catalog under BOTH locks so
  // a concurrent human UI downgrade cannot be overwritten with a stale `never` override.
  const releaseCatalogLock =
    approvalPolicy === "never" && existsSync(catalogFile)
      ? acquireLockSync(join(catalogRoot(), "sessions.lock"), options?.lockTimeoutMs)
      : undefined;
  let releasePermLock: (() => void) | undefined;
  const op = createCodexPermissionOp(pane, threadId, approvalPolicy, options?.syncDir);
  try {
    releasePermLock = acquireLockSync(codexPermissionsLock(), options?.lockTimeoutMs);
    if (releaseCatalogLock) {
      assertAutoDelegationAuthorizedUnlocked({ codexThreadId: threadId });
    }
    op.stage();
    op.commit();
  } catch (error) {
    op.rollback();
    throw error;
  } finally {
    op.cleanup();
    releasePermLock?.();
    releaseCatalogLock?.();
  }
}

export function readCodexTurnApprovalPolicy(
  pane: string | null | undefined,
  threadId: string,
  options?: { lockTimeoutMs?: number },
): string | undefined {
  if (!UUID.test(threadId)) return undefined;
  return lockedSharedSync(
    codexPermissionsLock(),
    () => {
      const path = join(stateDir(), "permissions", `${threadId}.json`);
      if (!existsSync(path)) return undefined;
      try {
        const row = object(readJson(path));
        if (
          row.protocol !== 1 ||
          row.thread_id !== threadId ||
          typeof row.approval_policy !== "string" ||
          !CODEX_APPROVAL_POLICIES.has(row.approval_policy) ||
          typeof row.pid !== "number" ||
          typeof row.start_ticks !== "string"
        ) {
          return undefined;
        }
        if (pane && existsSync(registryPath(pane))) {
          const owner = readRegistry(pane);
          if (owner.pid !== row.pid || owner.start_ticks !== row.start_ticks) return undefined;
        } else if (startTicks(row.pid) !== row.start_ticks) {
          return undefined;
        }
        return row.approval_policy;
      } catch {
        return undefined;
      }
    },
    options?.lockTimeoutMs ?? 5_000,
  );
}

export function codexConfigApprovalPolicy(): string | undefined {
  const path = join(process.env.CODEX_HOME || join(home(), ".codex"), "config.toml");
  if (!existsSync(path)) return undefined;
  try {
    const content = readFileSync(path, "utf8");
    if (content.length > 256 * 1024) return undefined;
    for (const rawLine of content.split(/\r?\n/)) {
      const trimmed = rawLine.trim();
      if (!trimmed || trimmed.startsWith("#")) continue;
      if (trimmed.startsWith("[")) break;
      const match = /^approval_policy\s*=\s*(?:"([^"\\]+)"|'([^']+)')(?:\s*(?:#.*)?)?$/.exec(
        trimmed,
      );
      if (match) return match[1] ?? match[2];
    }
  } catch {
    /* fail closed */
  }
  return undefined;
}

function parseCodexTurnStart(
  line: string,
): { threadId: string; policy: string | undefined } | undefined {
  if (!line.includes('"turn/start"')) return undefined;
  let msg: ObjectValue;
  try {
    msg = object(parse(line));
  } catch {
    return undefined;
  }
  if (msg.method !== "turn/start") return undefined;
  const params = optionalObject(msg.params);
  if (typeof params.threadId !== "string" || !UUID.test(params.threadId)) return undefined;
  const policy = typeof params.approvalPolicy === "string" ? params.approvalPolicy : undefined;
  return { threadId: params.threadId, policy };
}

export function observeCodexProxyLine(
  pane: string,
  line: string,
  options?: { lockTimeoutMs?: number; syncDir?: (dirPath: string) => void },
): void {
  const parsed = parseCodexTurnStart(line);
  if (!parsed) return;
  recordCodexTurnApprovalPolicy(pane, parsed.threadId, parsed.policy, options);
}

function stageCodexTurnApprovalPolicy(
  pane: string,
  threadId: string,
  approvalPolicy?: string,
  options?: { lockTimeoutMs?: number; syncDir?: (dirPath: string) => void },
): StandaloneSideEffect {
  let releasePermLock: (() => void) | undefined;
  const op = createCodexPermissionOp(pane, threadId, approvalPolicy, options?.syncDir);
  return {
    async prepare() {
      if (!UUID.test(threadId)) return;
      releasePermLock = await acquireLock(codexPermissionsLock(), options?.lockTimeoutMs);
      op.stage();
    },
    commit() {
      op.commit();
    },
    rollback() {
      op.rollback();
    },
    cleanup() {
      op.cleanup();
      releasePermLock?.();
      releasePermLock = undefined;
    },
  };
}

export async function observeCodexHumanTurn(
  pane: string,
  line: string,
  options?: { lockTimeoutMs?: number; syncDir?: (dirPath: string) => void },
): Promise<void> {
  const parsed = parseCodexTurnStart(line);
  if (!parsed) return;
  const { threadId, policy } = parsed;
  const recognized =
    policy === undefined ||
    policy === "" ||
    policy === "default" ||
    CODEX_APPROVAL_POLICIES.has(policy);
  if (!recognized) return;
  const explicitManual =
    policy !== undefined &&
    policy !== "" &&
    policy !== "default" &&
    policy !== "never" &&
    CODEX_APPROVAL_POLICIES.has(policy);
  await reconcileStandaloneDelegationTransaction(
    { codexThreadId: threadId },
    explicitManual,
    stageCodexTurnApprovalPolicy(pane, threadId, policy, options),
    options?.lockTimeoutMs,
    options?.syncDir,
  );
}

export async function proxy(pane: string): Promise<void> {
  const endpoint = resolvePaneEndpoint(pane);
  if (endpoint.kind === "harness") {
    await bridgeSocket(endpoint.socket);
    return;
  }
  await websocketProxy(endpoint.socket, Bun.stdin.stream(), undefined, (line) =>
    observeCodexHumanTurn(pane, line.toString("utf8")),
  );
}

function hasControlChar(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 32 || code === 127) return true;
  }
  return false;
}

/** Atomically create a draft session row (if absent) and open it in one host process. */
export async function sessionCreateOpen(rawParams: unknown, binary: string): Promise<Json> {
  const p = object(rawParams);
  const id = string(p.id);
  const provider = string(p.provider);
  const title = p.title === undefined ? "" : string(p.title);
  check(SESSION_ID.test(id), "invalid session ID");
  check(provider === "claude" || isChatProvider(provider), "invalid provider");
  check(Buffer.byteLength(title) <= 512, "invalid session parameters");
  let cwd: string | null = null;
  if (p.cwd !== undefined && p.cwd !== null) {
    const trimmed = string(p.cwd).trim();
    if (trimmed) {
      check(
        trimmed.startsWith("/") && Buffer.byteLength(trimmed) <= 4096 && !hasControlChar(trimmed),
        "invalid session parameters",
      );
      cwd = trimmed;
    }
  }
  const now = Date.now();
  let handoff: SessionHandoffOrigin | undefined;
  if (p.handoff !== undefined && p.handoff !== null) {
    handoff = sessionHandoffOrigin(p.handoff);
    if (!handoff.handed_off_at_ms || handoff.handed_off_at_ms <= 0) {
      handoff = { ...handoff, handed_off_at_ms: now };
    }
  }
  await locked(join(catalogRoot(), "sessions.lock"), () => {
    const current = catalogUnlocked();
    const existing = current.sessions.find((row) => row.id === id);
    if (existing) {
      check(existing.provider === provider && !existing.archived, "session ID already exists");
      return;
    }
    const draft = session({
      id,
      provider,
      reference: null,
      automatic_title: title.length === 0,
      title,
      cwd,
      preview: "",
      archived: false,
      created_ms: now,
      updated_ms: now,
      terminal_id: "",
      pane_id: "",
      workspace_id: "",
      agent_name: "",
      subagents: [],
      ...(handoff ? { handoff } : {}),
    });
    check(!sessionDeleted(draft), "session has been deleted");
    current.sessions.push(draft);
    saveCatalogUnlocked(current);
  });
  return sessionOpen(id, binary, true, handoff);
}
export async function sessionOpen(
  id: string,
  binary: string,
  allowArchived = true,
  handoff?: SessionHandoffOrigin,
): Promise<Json> {
  return locked(sessionLock(id), async () => {
    const found = await sessionForUpdate(id);
    check(found, "session not found");
    check(allowArchived || !found.archived, "remote session is archived");
    let revision: number | undefined;
    const applyPatch = async (fields: Partial<SessionRecord>): Promise<SessionRecord> => {
      const patched = await patchSessionWithRevision(id, fields);
      revision = patched.revision;
      return patched.record;
    };
    let record: SessionRecord = handoff && !found.handoff ? await applyPatch({ handoff }) : found;
    const provider = record.provider;
    const previousPane = record.pane_id;
    check(
      isManagedProvider(provider) || !previousPane || isValidOwnerHandle(previousPane),
      "release the original backend owner before reopening",
    );
    const thread = codexThread(record);
    if (thread)
      await locked(join(catalogRoot(), "sessions.lock"), () => setCodexArchived(thread, false));
    const opened = async (agent: ObjectValue, currentRecord: SessionRecord = record) => {
      let latest = currentRecord;
      if (latest.archived) latest = await applyPatch({ archived: false });
      const currentRevision = revision ?? (await catalogRead()).revision;
      return { agent, record: json(latest), revision: currentRevision };
    };
    if (isManagedProvider(provider)) {
      const managed = await openHarness(record);
      const managedRef = parseReference(managed.agent_session);
      const runtime = runtimeAttachmentFromAgent(
        managed,
        string(managed.pane_id),
        managedRef?.value,
      );
      const updated = await applyPatch({
        reference: managedRef,
        terminal_id: string(managed.terminal_id),
        pane_id: string(managed.pane_id),
        workspace_id: string(managed.workspace_id),
        agent_name: optionalString(managed.name),
        ...(runtime ? { runtime } : {}),
        ...(record.archived ? { archived: false } : {}),
      });
      return opened(managed, updated);
    }
    check(
      Bun.which(provider, { PATH: process.env.PATH ?? "" }),
      "backend is not installed or connected",
    );
    const backendKind = detectTerminalBackend(binary);
    const crossesBackend =
      previousPane &&
      (isHerdrCoreHandle(previousPane) ? backendKind !== "herdr_core" : backendKind !== "none");
    if (crossesBackend && provider === "codex" && existsSync(registryPath(previousPane))) {
      const previous = object(readJson(registryPath(previousPane)));
      check(
        startTicks(Number(previous.pid)) !== previous.start_ticks &&
          !(await listening(string(previous.socket))),
        "release the original backend owner before switching terminals",
      );
    }
    if (backendKind === "none") {
      check(
        provider === "codex",
        "terminal backend unavailable; only managed harnesses or direct Codex sessions can open without Herdr",
      );
      const fallbackUuid = deterministicSessionUuid(id);
      const directHandle =
        record.pane_id && isDirectCodexHandle(record.pane_id)
          ? record.pane_id
          : `codex:${record.reference?.kind === "id" && UUID.test(record.reference.value) ? record.reference.value : fallbackUuid}`;
      let ref = record.reference;
      if (ref) check(ref.kind === "id" && UUID.test(ref.value), "invalid Codex session reference");
      const missing = ref && !codexHistoryFiles(ref.value).length;
      if (missing)
        check(previousPane && !crossesBackend, "saved thread unavailable on this terminal");
      const { info, spawned } = await ensureWithStatus(
        directHandle,
        "none",
        record.cwd ?? undefined,
      );
      let agentStatus = "idle";
      try {
        if (!spawned) {
          await noteSessionOpen(directHandle);
          await reserveExisting(info);
        }
        if (ref && missing) {
          const loaded = array(
            object(await backendRpc(directHandle, "thread/loaded/list", {})).data,
          );
          check(!loaded.includes(ref.value), "unpersisted session is still loaded");
          ref = null;
        }
        if (!ref) {
          const createdThread = await createOwnedThreadOnSocket(
            info.socket,
            record.cwd ?? home(),
            record.title,
          );
          ref = { source: "kite:codex", agent: "codex", kind: "id", value: createdThread };
        } else {
          agentStatus = await ensureThreadLoadedOnSocket(info.socket, ref.value);
        }
      } catch (error) {
        if (spawned) await rollbackFreshCodexOwner(info, directHandle);
        else await ready(info);
        throw error;
      }
      await ready(info);
      const name = `kite-codex-${id.slice(0, 8)}`;
      const runtime = {
        backend: "direct" as const,
        handle: directHandle,
        owner_id: ref.value,
      };
      const updated = await applyPatch({
        reference: ref,
        pane_id: directHandle,
        terminal_id: directHandle,
        workspace_id: "direct",
        agent_name: name,
        runtime,
        ...(record.archived ? { archived: false } : {}),
      });
      return opened(
        {
          terminal_id: directHandle,
          pane_id: directHandle,
          tab_id: directHandle,
          workspace_id: "direct",
          name,
          title: record.title,
          agent: "codex",
          cwd: record.cwd ?? home(),
          agent_status: agentStatus,
          revision: 1,
          state_change_seq: 1,
          launch_pending: false,
          interactive_ready: true,
          agent_session: json(ref),
          runtime: json(runtime),
        },
        updated,
      );
    }
    // A new draft has neither a thread nor a previous terminal to rediscover.
    let agents =
      record.reference || record.terminal_id
        ? array((await api(binary, "agent.list", {})).agents).map(object)
        : [];
    const existing = agents.find((a) => sameReference(a, record));
    if (existing) {
      if (provider === "codex") await noteSessionOpen(string(existing.pane_id));
      const runtime = runtimeAttachmentFromAgent(
        existing,
        optionalString(existing.pane_id) || undefined,
        record.reference?.value,
      );
      if (runtime)
        record = await applyPatch({
          runtime,
          pane_id: string(existing.pane_id),
          terminal_id: string(existing.terminal_id),
          workspace_id: string(existing.workspace_id),
          ...(record.archived ? { archived: false } : {}),
        });
      return opened(existing, record);
    }
    const pending = agents.find(
      (a) =>
        record.terminal_id &&
        a.terminal_id === record.terminal_id &&
        (a.launch_pending || a.agent === provider),
    );
    if (pending) {
      if (provider === "codex")
        try {
          await bind(string(pending.pane_id), binary, record.reference?.value);
        } catch {
          /* inspect lost start without replay */
        }
      agents = array((await api(binary, "agent.list", {})).agents).map(object);
      const current = agents.find((a) => a.terminal_id === pending.terminal_id) ?? pending;
      check(
        !record.reference || sameReference(current, record),
        "session identity changed; retry when the original owner is ready",
      );
      return opened(current, record);
    }
    const oldPane = crossesBackend ? undefined : record.pane_id;
    let owner: Registry | undefined;
    if (provider === "codex" && oldPane && existsSync(registryPath(oldPane))) {
      const saved = object(readJson(registryPath(oldPane)));
      let candidate: Registry | undefined;
      try {
        candidate = readRegistry(oldPane);
      } catch {
        check(
          startTicks(Number(saved.pid)) !== saved.start_ticks &&
            !(await listening(string(saved.socket))),
          "existing session backend is unavailable; inspect it before restoring",
        );
      }
      if (candidate) {
        const loaded = array(object(await backendRpc(oldPane, "thread/loaded/list", {})).data);
        if (!loaded.length || (record.reference && loaded.includes(record.reference.value)))
          owner = candidate;
        else throw new Error("existing Core owner has a different thread");
      }
    }
    let reference = record.reference;
    if (provider === "codex" && reference) {
      check(
        reference.kind === "id" && UUID.test(reference.value),
        "invalid Codex session reference",
      );
      if (!codexHistoryFiles(reference.value).length) {
        check(previousPane && !crossesBackend, "saved thread unavailable on this terminal");
        if (owner && oldPane)
          check(
            !array(object(await backendRpc(oldPane, "thread/loaded/list", {})).data).includes(
              reference.value,
            ),
            "unpersisted session is still loaded",
          );
        reference = null;
        record = await applyPatch({ reference: null });
      }
    }
    let pane: string | undefined;
    if (oldPane) {
      try {
        const p = object(
          (await api(binary, "pane.process_info", { pane_id: oldPane })).process_info,
        );
        if (isIdleShellProcessInfo(p) && p.kite_record === id) pane = oldPane;
      } catch (error) {
        check(
          error instanceof Error && error.message.includes("not_found"),
          "pane state unavailable",
        );
      }
    }
    const name = `kite-${provider}-${id.slice(0, 8)}`;
    // Fast direct Core launch for Codex when no reusable idle shell pane exists:
    // start app-server inside a Delegate=true scope, create/preload the thread over WS,
    // spawn `codex --remote` directly via `hc run --bg` (bypassing `/bin/sh` + `hc send`
    // + stale foreground polling), attach its PID to the owner scope, and persist once.
    if (provider === "codex" && !pane) {
      let info: Registry;
      let freshOwner: boolean;
      if (owner) {
        info = owner;
        freshOwner = false;
        await reserveExisting(info);
      } else {
        const tempHandle = `codex:${deterministicSessionUuid(id)}`;
        const socketKey = sha256(`${id}:${crypto.randomUUID()}`).slice(0, 20);
        const ensured = await ensureWithStatus(tempHandle, "none", record.cwd ?? undefined, {
          delegateScope: true,
          register: false,
          socketKey,
        });
        info = ensured.info;
        freshOwner = ensured.spawned;
      }
      let createdRawId: string | undefined;
      let registeredPane: string | undefined;
      try {
        let agentStatus = "idle";
        if (!reference) {
          const createdThread = await createOwnedThreadOnSocket(
            info.socket,
            record.cwd ?? home(),
            record.title,
          );
          reference = {
            source: "kite:codex",
            agent: "codex",
            kind: "id",
            value: createdThread,
          };
        } else {
          agentStatus = await ensureThreadLoadedOnSocket(info.socket, reference.value);
        }
        const launched = await launchCoreCodexTerminal(binary, {
          cwd: record.cwd ?? home(),
          label: name,
          kiteRecord: id,
          thread: reference.value,
          socket: info.socket,
        });
        createdRawId = launched.rawId;
        const targetPane = launched.pane;
        pane = targetPane;
        await locked(ownerLock(targetPane), () => {
          if (existsSync(registryPath(targetPane))) {
            let liveExisting = false;
            try {
              const existingOwner = readRegistry(targetPane);
              liveExisting =
                existingOwner.pid !== info.pid || existingOwner.start_ticks !== info.start_ticks;
            } catch {
              /* stale registry can be replaced */
            }
            check(!liveExisting, "new terminal already has a registered owner");
          }
          atomic(registryPath(targetPane), { ...info, pane: targetPane, last_open_ms: Date.now() });
          info = readRegistry(targetPane);
        });
        registeredPane = targetPane;
        if (useLinuxResourceBudget() && info.budget_unit) {
          const tuiPid = await inspectCoreTerminalPid(binary, targetPane, launched.pid);
          await attachCoreTerminal(
            info.budget_unit,
            targetPane,
            info.pid,
            info.start_ticks,
            tuiPid,
          );
        }
        await ready(info);
        const runtime = {
          backend: "herdr_core" as const,
          handle: launched.rawId,
          workspace_id: launched.workspaceId,
          owner_id: reference.value,
        };
        const updated = await applyPatch({
          reference,
          terminal_id: pane,
          pane_id: pane,
          workspace_id: launched.workspaceId,
          agent_name: name,
          runtime,
          ...(record.archived ? { archived: false } : {}),
        });
        if (!freshOwner && oldPane && oldPane !== targetPane) {
          try {
            await locked(ownerLock(oldPane), () => {
              if (!existsSync(registryPath(oldPane))) return;
              const current = object(readJson(registryPath(oldPane)));
              if (Number(current.pid) === info.pid && current.start_ticks === info.start_ticks) {
                unlinkSync(registryPath(oldPane));
              }
            });
          } catch {
            /* best-effort stale registry cleanup */
          }
        }
        return opened(
          {
            terminal_id: pane,
            pane_id: pane,
            tab_id: pane,
            workspace_id: launched.workspaceId,
            name,
            title: null,
            agent: "codex",
            cwd: record.cwd ?? home(),
            agent_status: agentStatus,
            revision: 0,
            state_change_seq: 0,
            launch_pending: false,
            interactive_ready: true,
            agent_session: json(reference),
            runtime: json(runtime),
          },
          updated,
        );
      } catch (error) {
        if (createdRawId) await killCoreTerminal(binary, createdRawId);
        if (freshOwner) {
          await rollbackFreshCodexOwner(info, registeredPane);
        } else {
          await ready(info);
          if (registeredPane) {
            const paneToClean = registeredPane;
            try {
              await locked(ownerLock(paneToClean), () => {
                if (!existsSync(registryPath(paneToClean))) return;
                const current = object(readJson(registryPath(paneToClean)));
                if (Number(current.pid) === info.pid && current.start_ticks === info.start_ticks) {
                  unlinkSync(registryPath(paneToClean));
                }
              });
            } catch {
              /* best-effort cleanup */
            }
          }
        }
        throw error;
      }
    }
    if (!pane) {
      const created = await api(binary, "workspace.create", {
        cwd: record.cwd ?? null,
        label: name,
        kite_record: id,
        focus: false,
      });
      pane = string(object(created.root_pane).pane_id);
      record = await applyPatch({
        workspace_id: string(object(created.workspace).workspace_id),
        pane_id: pane,
        terminal_id: string(object(created.root_pane).terminal_id),
        agent_name: name,
      });
    } else record = await applyPatch({ agent_name: name });
    let args: string[] = [],
      prepared: OwnerIdentity | undefined;
    if (provider === "codex") {
      let info: Registry;
      let spawned = false;
      if (owner && owner.pane !== pane) {
        check(!existsSync(registryPath(pane)), "new terminal already has a registered owner");
        atomic(registryPath(pane), { ...owner, pane });
        info = readRegistry(pane);
      } else {
        ({ info, spawned } = await ensureWithStatus(pane, binary, record.cwd ?? undefined));
      }
      if (!spawned) {
        await noteSessionOpen(pane);
        await reserveExisting(info);
      }
      if (!reference) {
        // Persist the provider identity before attaching the Codex frontend.
        const createdThread = await createOwnedThreadOnSocket(
          info.socket,
          record.cwd ?? home(),
          record.title,
        );
        reference = {
          source: "kite:codex",
          agent: "codex",
          kind: "id",
          value: createdThread,
        };
        record = await applyPatch({ reference });
      } else {
        await ensureThreadLoadedOnSocket(info.socket, reference.value);
      }
      args = [
        "--remote",
        `unix://${info.socket}`,
        "-c",
        "check_for_update_on_startup=false",
        "resume",
        reference.value,
      ];
    } else {
      const p = object((await api(binary, "pane.process_info", { pane_id: pane })).process_info);
      check(isIdleShellProcessInfo(p), "agent pane is not an available shell");
      prepared = await admit(pane, Number(p.shell_pid));
      if (reference) {
        const value =
          reference.kind === "id"
            ? reference.value
            : reference.kind === "path"
              ? basename(reference.value, ".jsonl")
              : "";
        check(/^[a-zA-Z0-9_-]+$/.test(value), "invalid Claude session ID");
        args = ["--resume", value];
        reference = { source: "kite:claude", agent: "claude", kind: "id", value };
      } else {
        const value = crypto.randomUUID();
        reference = { source: "kite:claude", agent: "claude", kind: "id", value };
        args = ["--session-id", value];
      }
    }
    const started = object(
      (
        await api(binary, "agent.start", {
          pane_id: pane,
          name,
          kind: provider,
          args,
          kite_record: id,
        })
      ).agent,
    );
    if (provider === "claude") await reportSessionBinding(pane, binary, reference.value, "claude");
    const startedRuntime = runtimeAttachmentFromAgent(started, pane, reference?.value);
    record = await applyPatch({
      terminal_id: string(started.terminal_id),
      pane_id: pane,
      workspace_id: string(started.workspace_id),
      agent_name: name,
      ...(startedRuntime ? { runtime: startedRuntime } : {}),
    });
    let bound = provider !== "codex";
    const confirmationDeadline = performance.now() + 8_000;
    for (
      let delay = 50;
      performance.now() < confirmationDeadline;
      delay = Math.min(200, delay * 2)
    ) {
      if (!bound) {
        try {
          await bind(pane, binary, reference?.value);
          bound = true;
        } catch (error) {
          if (error instanceof Error && error.message === "not_found") {
            throw new Error("Core terminal exited during Codex startup");
          }
          await sleep(delay);
          continue;
        }
      }
      const current = array((await api(binary, "agent.list", {})).agents)
        .map(object)
        .find((a) => a.terminal_id === started.terminal_id);
      if (current) {
        if (current.agent_session) {
          const parsedRef = parseReference(current.agent_session);
          check(same(reference, parsedRef), "Core returned a different provider thread");
          const currentRuntime = runtimeAttachmentFromAgent(current, pane, parsedRef?.value);
          const updated = await applyPatch({
            reference,
            ...(currentRuntime ? { runtime: currentRuntime } : {}),
            ...(record.archived ? { archived: false } : {}),
          });
          if (prepared) await ready(prepared);
          return opened(current, updated);
        }
      }
      await sleep(delay);
    }
    throw new Error("Core launch was not confirmed; inspect the terminal before retrying");
  });
}

export function installResourceHooks(): void {
  setResourceHooks({
    catalog: async () => (await catalogRead()).sessions,
    readRegistry,
    registryPath,
    ownerLock,
    sessionLock,
    managed: async (binary, table) => {
      const result: [OwnerIdentity, ProcessFact[]][] = [],
        records = (await catalogRead()).sessions;
      const claude = records.some((r) => r.provider === "claude" && r.reference)
        ? array((await api(binary, "agent.list", {})).agents).map(object)
        : [];
      for (const record of records) {
        try {
          const pane = record.pane_id;
          if (isManagedProvider(record.provider)) {
            const ref = record.reference;
            if (ref?.source !== "kite:harness" || ref.agent !== record.provider) continue;
            const path = harnessDirectory(ref.value),
              state = object(readJson(join(path, "state.json"))),
              info = harnessInfo(readJson(join(path, "session.json"))),
              item = table.get(Number(state.pid));
            if (
              !item ||
              item.started !== state.start_ticks ||
              info.id !== record.id ||
              info.provider !== record.provider
            )
              continue;
            const argv = processArgv(item.pid);
            if (
              (!argv.includes("harness-owner") &&
                !argv.some((arg) => basename(arg).startsWith("kite_harness_runtime."))) ||
              !argv.includes(ref.value)
            )
              continue;
            result.push([
              {
                pane: `kite-harness-${ref.value}`,
                pid: item.pid,
                start_ticks: item.started,
                registry_managed: false,
              },
              descendants(table, [item.pid]),
            ]);
          } else if (pane && record.provider === "claude") {
            if (!claude.some((a) => sameReference(a, record))) continue;
            const p = object(
                (await api(binary, "pane.process_info", { pane_id: pane })).process_info,
              ),
              item = table.get(Number(p.shell_pid));
            if (item)
              result.push([
                {
                  pane,
                  pid: item.pid,
                  start_ticks: item.started,
                  shell_pid: item.pid,
                  registry_managed: false,
                },
                descendants(table, [item.pid]),
              ]);
          } else if (pane && record.provider === "codex") {
            const owner = readRegistry(pane);
            let shellPid: number | undefined;
            if (!isDirectCodexHandle(pane) && detectTerminalBackend(binary) !== "none") {
              try {
                const p = object(
                  (await api(binary, "pane.process_info", { pane_id: pane })).process_info,
                );
                if (!isHerdrCoreHandle(pane) || p.kite_record === record.id)
                  shellPid = Number(p.shell_pid);
              } catch (error) {
                if (!(error instanceof Error && error.message.includes("not_found"))) throw error;
              }
            }
            const roots = shellPid ? [owner.pid, shellPid] : [owner.pid];
            result.push([
              shellPid ? { ...owner, shell_pid: shellPid } : owner,
              descendants(table, roots),
            ]);
          }
        } catch {
          /* ambiguous owner is not adopted */
        }
      }
      return result;
    },
  });
}
