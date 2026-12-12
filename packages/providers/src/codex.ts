import { chmodSync, closeSync, constants, existsSync, lstatSync, openSync, rmSync } from "node:fs";
import { basename, isAbsolute, join } from "node:path";
import {
  admit,
  descendants,
  type OwnerIdentity,
  type ProcessFact,
  ready,
  reserveExisting,
  scopeName,
  setResourceHooks,
} from "@kite/platform";
import {
  array,
  check,
  integer,
  isManagedProvider,
  type Json,
  json,
  type ObjectValue,
  object,
  optionalString,
  parse,
  reference as parseReference,
  type Reference,
  type SessionHandoffOrigin,
  type SessionRecord,
  string,
  UUID,
} from "@kite/protocol";
import {
  atomic,
  entry,
  home,
  locked,
  privateDir,
  processArgv,
  processContext,
  readJson,
  run,
  same,
  selfCommand,
  sha256,
  sleep,
  startTicks,
} from "@kite/runtime";
import { type RpcClient, RpcProcess } from "@kite/runtime/rpc";
import {
  bridgeSocket,
  listening,
  optionalObject,
  requirePrivateSocket,
} from "@kite/runtime/socket";
import { catalogRead, catalogRoot, patchSession, sessionLock, stateDir } from "./catalog";
import { codexHistoryFiles, codexThread, setCodexArchived } from "./codex-storage";
import { harnessDirectory, harnessInfo, openHarness } from "./harness";
import { codexConfigOverrides, kiteSystemPrompt } from "./kite-context";
import { sanitizedProxyEnv } from "./native/acp";
import { attachSubagents, codexSubagents } from "./subagents";
import {
  detectTerminalBackend,
  isDirectCodexHandle,
  isHerdrCoreHandle,
  isHerdrTuiPane,
  isValidOwnerHandle,
  rawTerminalRequest,
  runtimeAttachmentFromAgent,
} from "./terminal-backend";
import { websocketProxy, websocketRpc } from "./websocket";
export interface Registry extends OwnerIdentity {
  protocol: 1;
  socket: string;
  last_open_ms?: number;
}
export function paneKey(pane: string): string {
  check(isValidOwnerHandle(pane), "invalid pane ID");
  return sha256(pane).slice(0, 20);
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
async function rawHerdrRequest(binary: string, request: ObjectValue): Promise<ObjectValue> {
  return rawTerminalRequest(binary, request);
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
      if (agent.agent !== "codex" || typeof agent.pane_id !== "string") return agent;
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
      const source =
        optionalString(reference?.source) ||
        (isHerdrCoreHandle(pane)
          ? "hc:codex"
          : isDirectCodexHandle(pane)
            ? "kite:codex"
            : "herdr:codex");
      return {
        ...agent,
        ...(reconciled ? { agent_status: reconciled } : {}),
        agent_session: { source, agent: "codex", kind: "id", value: thread },
      };
    }),
  );
}

/** Preserve native RPC identities/errors and reconcile only successful agent discovery. */
export async function herdrRequest(binary: string, request: ObjectValue): Promise<ObjectValue> {
  const response = await rawHerdrRequest(binary, request);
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
  const result = await herdrRequest(binary, { id: "kite-backend", method, params });
  if (result.error) throw new Error(`herdr ${JSON.stringify(result.error)}`);
  return object(result.result);
}
// Provider environment and resource ownership are independent. A Core pane
// has no HERDR_* hooks but its shell must enter the scope before starting the
// foreground TUI, so both are covered during the first five-minute interval.
export function budgetedCodexCommand(pane: string, binary: string, launch: string[]): string[] {
  const kind = detectTerminalBackend(binary);
  if (
    (kind === "herdr_core" && isHerdrCoreHandle(pane)) ||
    (kind === "herdr_tui" && isHerdrTuiPane(pane))
  ) {
    return selfCommand(
      "resources",
      "exec-agent",
      "--pane",
      pane,
      "--herdr",
      binary,
      "--",
      ...launch,
    );
  }
  return selfCommand("resources", "exec-harness", "--pane", pane, "--", ...launch);
}

export async function ensure(
  pane: string,
  binary: string,
  explicitCwd?: string,
): Promise<Registry> {
  try {
    return readRegistry(pane);
  } catch {
    /* inspect under lease */
  }
  return locked(ownerLock(pane), async () => {
    try {
      return readRegistry(pane);
    } catch {
      /* stale registry */
    }
    const version = (await run(["codex", "--version"], { timeout: 10000 })).stdout.toString(),
      match = /(\d+)\.(\d+)\.(\d+)/.exec(version);
    const minimum = process.platform === "darwin" ? 166 : 164;
    check(
      match && (Number(match[1]) > 0 || Number(match[2]) >= minimum),
      `Codex 0.${minimum}.0 or newer is required`,
    );
    const backendKind = detectTerminalBackend(binary);
    const needsHerdrEnv =
      backendKind === "herdr_tui" && !isHerdrCoreHandle(pane) && !isDirectCodexHandle(pane);
    const env: NodeJS.ProcessEnv = {
      ...sanitizedProxyEnv(process.env),
      KITE_HOST_BACKEND_PATH: entry(),
    };
    for (const name of Object.keys(env)) {
      if (name.startsWith("HERDR_") || name.startsWith("HC_")) delete env[name];
    }
    delete env.CODEX_THREAD_ID;
    delete env.KITE_SESSION_ID;
    let cwd: string;
    if (needsHerdrEnv) {
      const processInfo = object(
          (await api(binary, "pane.process_info", { pane_id: pane })).process_info,
        ),
        shell = Number(processInfo.shell_pid),
        context = processContext(shell);
      cwd = context.cwd;
      if (process.platform === "darwin") {
        // SIP-protected shells can omit their environment from KERN_PROCARGS2.
        // Derive hook context from the verified pane API and configured server.
        const server = object(
          JSON.parse(
            (
              await run([binary, "status", "server", "--json"], { timeout: 5000 })
            ).stdout.toString(),
          ) as unknown,
        );
        const socket = string(server.socket);
        check(
          server.running === true &&
            server.compatible === true &&
            isAbsolute(socket) &&
            lstatSync(socket).isSocket() &&
            lstatSync(socket).uid === process.getuid?.(),
          "Herdr server identity unavailable",
        );
        env.HERDR_PANE_ID = pane;
        env.HERDR_SOCKET_PATH = socket;
      } else {
        for (const [name, value] of Object.entries(context.environment)) {
          if (name.startsWith("HERDR_")) env[name] = value;
        }
      }
      check(env.HERDR_PANE_ID === pane && env.HERDR_SOCKET_PATH, "pane environment unavailable");
    } else {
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
      cwd = resolvedCwd ?? home();
    }
    const runtime = `/run/user/${process.getuid?.()}`,
      root = privateDir(join(existsSync(runtime) ? runtime : stateDir(), "kite")),
      socket = join(root, `codex-${paneKey(pane)}.sock`);
    check(!(await listening(socket)), "unregistered live backend; inspect before retrying");
    const fd = openSync(
      join(stateDir(), `${paneKey(pane)}.log`),
      constants.O_WRONLY | constants.O_CREAT | constants.O_APPEND,
      0o600,
    );
    const launch = [
      "codex",
      "-c",
      "check_for_update_on_startup=false",
      ...codexConfigOverrides(process.env, undefined, undefined, undefined, cwd),
      "app-server",
      "--listen",
      `unix://${socket}`,
    ];
    const command =
      process.platform === "darwin" ? launch : budgetedCodexCommand(pane, binary, launch);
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
      ...(process.platform === "linux" ? { budget_unit: scopeName(pane, child.pid, ticks) } : {}),
    };
    for (let i = 0; i < 100; i++) {
      check(child.exitCode === null, "Codex backend exited; inspect private host log");
      if (await listening(socket)) {
        chmodSync(socket, 0o600);
        atomic(registryPath(pane), info);
        return readRegistry(pane);
      }
      await sleep(100);
    }
    child.kill();
    throw new Error("Codex backend startup timed out");
  });
}
export async function backendRpc(
  pane: string,
  method: string,
  params: Json,
  timeout = 10000,
): Promise<Json> {
  return withBackendRpc(pane, timeout, (rpc) => rpc.call(method, params, timeout));
}

async function withBackendRpc<T>(
  pane: string,
  timeout: number,
  run: (rpc: RpcClient) => Promise<T>,
): Promise<T> {
  const rpc = pane.startsWith("kite-harness-")
    ? new RpcProcess(selfCommand("proxy", "--pane", pane), home())
    : websocketRpc(readRegistry(pane).socket);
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
async function codexMinorVersion(): Promise<[number, number] | null> {
  try {
    const version = (await run(["codex", "--version"], { timeout: 10000 })).stdout.toString(),
      match = /(\d+)\.(\d+)\.(\d+)/.exec(version);
    return match ? [Number(match[1]), Number(match[2])] : null;
  } catch {
    return null;
  }
}

async function createOwnedThread(pane: string, cwd: string, title: string): Promise<string> {
  return withBackendRpc(pane, 25_000, async (rpc) => {
    try {
      await rpc.call("account/read", { refreshToken: false }, 20_000);
    } catch {
      /* read-only warmup is optional for non-ChatGPT auth */
    }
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
    // connection alive until this succeeds so the TUI can resume it immediately.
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
export async function reportSessionBinding(
  pane: string,
  binary: string,
  thread: string,
): Promise<void> {
  if (detectTerminalBackend(binary) === "none") return;
  const source = isHerdrCoreHandle(pane) ? "hc:codex" : "herdr:codex";
  await api(binary, "pane.report_agent_session", {
    pane_id: pane,
    source,
    agent: "codex",
    agent_session_id: thread,
    // Herdr's native SessionStart hook orders reports by Unix nanoseconds.
    seq: Date.now() * 1_000_000,
    session_start_source: "resume",
    // Herdr persists only a bare command name, never an interpreter path.
    resume_argv: [
      "kite-node",
      "backend",
      "tui",
      "--pane",
      pane,
      "--herdr",
      binary,
      "--thread",
      thread,
    ],
  });
  // Verify what Herdr actually applied, without reconciliation masking a rejected report.
  const response = await rawHerdrRequest(binary, {
    id: "kite-binding",
    method: "agent.list",
    params: {},
  });
  check(!response.error, "Herdr session binding verification failed");
  const agents = array(object(response.result).agents).map(object);
  check(
    agents.some(
      (agent) =>
        agent.pane_id === pane &&
        same(agent.agent_session, {
          source,
          agent: "codex",
          kind: "id",
          value: thread,
        }),
    ),
    "Herdr did not apply the verified Codex session binding",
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
const CROSS_SOURCE_PREFIX = /^(?:herdr|hc|kite):/;

export function sameCanonicalReference(
  a: Reference | null | undefined,
  b: Reference | null | undefined,
): boolean {
  if (!a || !b) return false;
  if (same(a, b)) return true;
  if (
    (a.agent === "codex" || a.agent === "claude") &&
    a.agent === b.agent &&
    a.kind === "id" &&
    b.kind === "id" &&
    a.value === b.value &&
    CROSS_SOURCE_PREFIX.test(a.source) &&
    CROSS_SOURCE_PREFIX.test(b.source)
  ) {
    return true;
  }
  return false;
}

export function sameReference(agent: ObjectValue, record: SessionRecord): boolean {
  if (!record.reference || record.reference.agent !== record.provider) return false;
  const raw = agent.agent_session;
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return false;
  try {
    const agentRef = parseReference(raw);
    return sameCanonicalReference(agentRef, record.reference);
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
const MAX_OBSERVED_PROXY_LINE = 256 * 1024;

export function codexPermissionPath(threadId: string): string {
  check(UUID.test(threadId), "invalid Codex thread ID");
  return join(privateDir(join(stateDir(), "permissions")), `${threadId}.json`);
}

export function recordCodexTurnApprovalPolicy(
  pane: string,
  threadId: string,
  approvalPolicy?: string,
): void {
  if (!UUID.test(threadId)) return;
  const path = codexPermissionPath(threadId);
  if (!approvalPolicy || approvalPolicy === "default") {
    rmSync(path, { force: true });
    return;
  }
  if (!CODEX_APPROVAL_POLICIES.has(approvalPolicy)) return;
  const owner = readRegistry(pane);
  atomic(path, {
    protocol: 1,
    pane,
    pid: owner.pid,
    start_ticks: owner.start_ticks,
    thread_id: threadId,
    approval_policy: approvalPolicy,
    updated_ms: Date.now(),
  });
}

export function readCodexTurnApprovalPolicy(
  pane: string | null | undefined,
  threadId: string,
): string | undefined {
  if (!UUID.test(threadId)) return undefined;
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
}

export function observeCodexProxyLine(pane: string, line: string): void {
  if (!line.includes('"turn/start"')) return;
  try {
    const msg = object(parse(line));
    if (msg.method !== "turn/start") return;
    const params = optionalObject(msg.params);
    if (typeof params.threadId !== "string" || !UUID.test(params.threadId)) return;
    const policy = typeof params.approvalPolicy === "string" ? params.approvalPolicy : undefined;
    recordCodexTurnApprovalPolicy(pane, params.threadId, policy);
  } catch {
    /* never interrupt proxy forwarding on malformed or partial client input */
  }
}

function observeCodexProxyInput(
  pane: string,
  source: ReadableStream<Uint8Array>,
): ReadableStream<Uint8Array> {
  let chunks: Uint8Array[] = [];
  let pendingBytes = 0;
  let skipping = false;
  const flushLine = () => {
    if (!skipping && pendingBytes > 0) {
      const line = Buffer.concat(chunks, pendingBytes).toString("utf8");
      observeCodexProxyLine(pane, line);
    }
    chunks = [];
    pendingBytes = 0;
    skipping = false;
  };
  return source.pipeThrough(
    new TransformStream<Uint8Array, Uint8Array>({
      transform(chunk, controller) {
        controller.enqueue(chunk);
        let offset = 0;
        while (offset < chunk.length) {
          const nl = chunk.indexOf(10, offset);
          const end = nl >= 0 ? nl : chunk.length;
          if (!skipping && end > offset) {
            const slice = chunk.subarray(offset, end);
            if (pendingBytes + slice.length <= MAX_OBSERVED_PROXY_LINE) {
              chunks.push(slice);
              pendingBytes += slice.length;
            } else {
              chunks = [];
              pendingBytes = 0;
              skipping = true;
            }
          }
          if (nl >= 0) {
            flushLine();
            offset = nl + 1;
          } else {
            break;
          }
        }
      },
      flush() {
        flushLine();
      },
    }),
  );
}

export async function proxy(pane: string): Promise<void> {
  if (pane.startsWith("kite-harness-")) {
    const path = harnessDirectory(pane.slice("kite-harness-".length));
    await bridgeSocket(join(path, "owner.sock"));
    return;
  }
  await websocketProxy(readRegistry(pane).socket, observeCodexProxyInput(pane, Bun.stdin.stream()));
}
export async function sessionOpen(
  id: string,
  binary: string,
  allowArchived = true,
  handoff?: SessionHandoffOrigin,
): Promise<Json> {
  return locked(sessionLock(id), async () => {
    const found = (await catalogRead()).sessions.find((r) => r.id === id);
    check(found, "session not found");
    check(allowArchived || !found.archived, "remote session is archived");
    let record: SessionRecord =
      handoff && !found.handoff ? await patchSession(id, { handoff }) : found;
    const provider = record.provider;
    const thread = codexThread(record);
    if (thread)
      await locked(join(catalogRoot(), "sessions.lock"), () => setCodexArchived(thread, false));
    const opened = async (agent: ObjectValue) => {
      if (provider === "codex" && found.archived) await patchSession(id, { archived: false });
      return { agent };
    };
    if (isManagedProvider(provider)) {
      const managed = await openHarness(record);
      const managedRef = parseReference(managed.agent_session);
      const runtime = runtimeAttachmentFromAgent(
        binary,
        managed,
        string(managed.pane_id),
        managedRef?.value,
      );
      await patchSession(id, {
        reference: managedRef,
        terminal_id: string(managed.terminal_id),
        pane_id: string(managed.pane_id),
        workspace_id: string(managed.workspace_id),
        agent_name: optionalString(managed.name),
        ...(runtime ? { runtime } : {}),
      });
      return { agent: managed };
    }
    check(
      Bun.which(provider, { PATH: process.env.PATH ?? "" }),
      "backend is not installed or connected",
    );
    const backendKind = detectTerminalBackend(binary);
    // An open owner still belongs to its original terminal backend. A cutover
    // must drain it there; a new pane is never proof the old owner disappeared.
    const previousPane = record.pane_id;
    const crossesBackend =
      previousPane &&
      ((isHerdrTuiPane(previousPane) && backendKind !== "herdr_tui") ||
        (isHerdrCoreHandle(previousPane) && backendKind !== "herdr_core") ||
        (isDirectCodexHandle(previousPane) && backendKind !== "none"));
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
      const digest = sha256(id);
      const fallbackUuid = [
        digest.slice(0, 8),
        digest.slice(8, 12),
        digest.slice(12, 16),
        digest.slice(16, 20),
        digest.slice(20, 32),
      ].join("-");
      const directHandle =
        record.pane_id && isDirectCodexHandle(record.pane_id)
          ? record.pane_id
          : `codex:${record.reference?.kind === "id" && UUID.test(record.reference.value) ? record.reference.value : fallbackUuid}`;
      const info = await ensure(directHandle, "none", record.cwd ?? undefined);
      await noteSessionOpen(directHandle);
      await reserveExisting(info);
      let ref = record.reference;
      if (ref) {
        check(ref.kind === "id" && UUID.test(ref.value), "invalid Codex session reference");
        if (!codexHistoryFiles(ref.value).length) {
          check(!crossesBackend, "saved thread unavailable during terminal migration");
          const loaded = array(
            object(await backendRpc(directHandle, "thread/loaded/list", {})).data,
          );
          check(!loaded.includes(ref.value), "unpersisted session is still loaded");
          ref = null;
        }
      }
      if (!ref) {
        const createdThread = await createOwnedThread(
          directHandle,
          record.cwd ?? home(),
          record.title,
        );
        ref = { source: "kite:codex", agent: "codex", kind: "id", value: createdThread };
      }
      const name = `kite-codex-${id.slice(0, 8)}`;
      const runtime = {
        backend: "direct" as const,
        handle: directHandle,
        owner_id: ref.value,
      };
      await patchSession(id, {
        reference: ref,
        pane_id: directHandle,
        terminal_id: directHandle,
        workspace_id: "direct",
        agent_name: name,
        runtime,
      });
      return opened({
        terminal_id: directHandle,
        pane_id: directHandle,
        tab_id: directHandle,
        workspace_id: "direct",
        name,
        title: record.title,
        agent: "codex",
        cwd: record.cwd ?? home(),
        agent_status: "idle",
        revision: 1,
        state_change_seq: 1,
        launch_pending: false,
        interactive_ready: true,
        agent_session: json(ref),
        runtime: json(runtime),
      });
    }
    let agents = array((await api(binary, "agent.list", {})).agents).map(object);
    const existing = agents.find((a) => sameReference(a, record));
    if (existing) {
      if (provider === "codex") await noteSessionOpen(string(existing.pane_id));
      const runtime = runtimeAttachmentFromAgent(
        binary,
        existing,
        optionalString(existing.pane_id) || undefined,
        record.reference?.value,
      );
      if (runtime)
        await patchSession(id, {
          runtime,
          ...(backendKind === "herdr_core"
            ? {
                pane_id: string(existing.pane_id),
                terminal_id: string(existing.terminal_id),
                workspace_id: string(existing.workspace_id),
              }
            : {}),
        });
      return opened(existing);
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
      return opened(current);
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
        else if (backendKind === "herdr_core")
          throw new Error("existing Core owner has a different thread");
      }
    }
    let reference = record.reference;
    if (provider === "codex" && reference) {
      check(
        reference.kind === "id" && UUID.test(reference.value),
        "invalid Codex session reference",
      );
      if (!codexHistoryFiles(reference.value).length) {
        check(!crossesBackend, "saved thread unavailable during terminal migration");
        if (owner && oldPane)
          check(
            !array(object(await backendRpc(oldPane, "thread/loaded/list", {})).data).includes(
              reference.value,
            ),
            "unpersisted session is still loaded",
          );
        reference = null;
        record = await patchSession(id, { reference: null });
      }
    }
    let pane: string | undefined;
    if (oldPane) {
      try {
        const p = object(
          (await api(binary, "pane.process_info", { pane_id: oldPane })).process_info,
        );
        if (
          p.shell_pid === p.foreground_process_group_id &&
          (backendKind !== "herdr_core" || (p.kite_record === id && p.foreground_known))
        )
          pane = oldPane;
      } catch (error) {
        check(
          error instanceof Error && error.message.includes("not_found"),
          "pane state unavailable",
        );
      }
    }
    const name = `kite-${provider}-${id.slice(0, 8)}`;
    if (!pane) {
      const created = await api(binary, "workspace.create", {
        cwd: record.cwd ?? null,
        label: name,
        ...(backendKind === "herdr_core" ? { kite_record: id } : {}),
        focus: false,
      });
      pane = string(object(created.root_pane).pane_id);
      record = await patchSession(id, {
        workspace_id: string(object(created.workspace).workspace_id),
        pane_id: pane,
        terminal_id: string(object(created.root_pane).terminal_id),
        agent_name: name,
      });
    } else record = await patchSession(id, { agent_name: name });
    let args: string[] = [],
      prepared: OwnerIdentity | undefined;
    if (provider === "codex") {
      let info: Registry;
      if (owner && owner.pane !== pane) {
        check(!existsSync(registryPath(pane)), "new terminal already has a registered owner");
        atomic(registryPath(pane), { ...owner, pane });
        info = readRegistry(pane);
      } else info = await ensure(pane, binary, record.cwd ?? undefined);
      await noteSessionOpen(pane);
      await reserveExisting(info);
      const version = !reference ? await codexMinorVersion() : null;
      const precreate =
        !reference &&
        (process.platform === "darwin" ||
          backendKind === "herdr_core" ||
          (version !== null && (version[0] > 0 || version[1] >= 166)));
      if (precreate) {
        // Codex 0.166+ TUI can open on its home screen without a loaded thread
        // or fail bootstrap if workspace routing discovery is still warming up.
        // Pre-warm and persist the Kite-owned thread before attaching the TUI.
        const thread = await createOwnedThread(pane, record.cwd ?? home(), record.title);
        reference = {
          source: backendKind === "herdr_core" ? "hc:codex" : "herdr:codex",
          agent: "codex",
          kind: "id",
          value: thread,
        };
        record = await patchSession(id, { reference });
      } else {
        try {
          await backendRpc(pane, "account/read", { refreshToken: false }, 20_000);
        } catch {
          /* read-only warmup is optional */
        }
      }
      args = [
        "--remote",
        `unix://${info.socket}`,
        "-c",
        "check_for_update_on_startup=false",
        ...(reference ? ["resume", reference.value] : []),
      ];
    } else {
      const p = object((await api(binary, "pane.process_info", { pane_id: pane })).process_info);
      check(p.shell_pid === p.foreground_process_group_id, "agent pane is not an available shell");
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
        if (backendKind === "herdr_core")
          reference = { source: "hc:claude", agent: "claude", kind: "id", value };
      } else if (backendKind === "herdr_core") {
        const value = crypto.randomUUID();
        reference = { source: "hc:claude", agent: "claude", kind: "id", value };
        args = ["--session-id", value];
      }
    }
    let started = object(
      (
        await api(binary, "agent.start", {
          pane_id: pane,
          name,
          kind: provider,
          args,
          ...(backendKind === "herdr_core" ? { kite_record: id } : {}),
        })
      ).agent,
    );
    if (provider === "claude" && backendKind === "herdr_core" && reference) {
      await api(binary, "pane.report_agent_session", {
        pane_id: pane,
        agent: provider,
        agent_session_id: reference.value,
      });
    }
    const startedRuntime = runtimeAttachmentFromAgent(binary, started, pane, reference?.value);
    await patchSession(id, {
      terminal_id: string(started.terminal_id),
      pane_id: pane,
      workspace_id: string(started.workspace_id),
      agent_name: name,
      ...(startedRuntime ? { runtime: startedRuntime } : {}),
    });
    for (let i = 0; i < 40; i++) {
      if (provider === "codex")
        try {
          await bind(pane, binary, reference?.value);
        } catch {
          if (backendKind === "herdr_core") {
            await sleep(200);
            continue;
          }
          /* TUI may still be bootstrapping */
        }
      const current = array((await api(binary, "agent.list", {})).agents)
        .map(object)
        .find((a) => a.terminal_id === started.terminal_id);
      if (current) {
        started = current;
        if (current.agent_session) {
          const parsedRef = parseReference(current.agent_session);
          if (backendKind === "herdr_core" && reference) {
            check(
              sameCanonicalReference(reference, parsedRef),
              "Core returned a different provider thread",
            );
          }
          const currentRuntime = runtimeAttachmentFromAgent(
            binary,
            current,
            pane,
            parsedRef?.value,
          );
          await patchSession(id, {
            reference:
              reference && sameCanonicalReference(reference, parsedRef) ? reference : parsedRef,
            ...(currentRuntime ? { runtime: currentRuntime } : {}),
          });
          if (prepared) await ready(prepared);
          return opened(current);
        }
      }
      await sleep(200);
    }
    check(
      backendKind !== "herdr_core",
      "Core launch was not confirmed; inspect the terminal before retrying",
    );
    return opened(started);
  });
}
export async function upgrade(pane: string, binary: string): Promise<Json> {
  const agent = array((await api(binary, "agent.list", {})).agents)
    .map(object)
    .find((a) => a.pane_id === pane);
  check(
    agent && agent.agent === "codex" && ["idle", "done"].includes(String(agent.agent_status)),
    "only an idle Codex pane can be upgraded",
  );
  const thread = object(agent.agent_session);
  check(
    thread.kind === "id" && UUID.test(string(thread.value)),
    "persisted Codex thread ID required",
  );
  const info = await ensure(pane, binary),
    p = object((await api(binary, "pane.process_info", { pane_id: pane })).process_info),
    front = array(p.foreground_processes).map(object);
  check(
    front.length === 1 &&
      front[0]?.name === "codex" &&
      array(front[0]?.argv).includes("--no-daemon"),
    "expected one idle in-process Codex TUI",
  );
  const pid = Number(front[0]?.pid),
    ticks = startTicks(pid);
  const fresh = array((await api(binary, "agent.list", {})).agents)
    .map(object)
    .find((a) => a.pane_id === pane);
  check(
    fresh &&
      ["idle", "done"].includes(String(fresh.agent_status)) &&
      JSON.stringify(fresh.agent_session) === JSON.stringify(thread) &&
      startTicks(pid) === ticks,
    "session became active; upgrade cancelled",
  );
  process.kill(pid, "SIGTERM");
  for (let i = 0; i < 100 && startTicks(pid); i++) await sleep(100);
  check(!startTicks(pid), "old session did not stop");
  await sleep(500);
  await api(binary, "agent.start", {
    pane_id: pane,
    name: agent.name,
    kind: "codex",
    args: [
      "--remote",
      `unix://${info.socket}`,
      "-c",
      "check_for_update_on_startup=false",
      "resume",
      string(thread.value),
    ],
  });
  for (let i = 0; i < 100; i++) {
    try {
      await bind(pane, binary, string(thread.value));
    } catch {
      /* wait for native TUI */
    }
    const current = array((await api(binary, "agent.list", {})).agents)
      .map(object)
      .find((a) => a.pane_id === pane);
    if (current?.interactive_ready && object(current.agent_session).value === thread.value)
      return { thread: thread.value, pane, protocol: 1 };
    await sleep(200);
  }
  throw new Error("TUI resume not confirmed; inspect pane, do not create another thread");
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
