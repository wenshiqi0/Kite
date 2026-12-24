import {
  closeSync,
  existsSync,
  fstatSync,
  lstatSync,
  openSync,
  readdirSync,
  readFileSync,
  readSync,
  realpathSync,
  statSync,
  unlinkSync,
} from "node:fs";
import { hostname, userInfo } from "node:os";
import { join } from "node:path";
import {
  killScope,
  type OwnerIdentity,
  reclaimCache,
  SLICE,
  scopeName,
  stopOwner,
} from "@kite/platform";
import {
  array,
  type Catalog,
  check,
  isChatProvider,
  isManagedProvider,
  type Json,
  json,
  type ObjectValue,
  object,
  optionalString,
  type Provider,
  RPC_LIMIT,
  type SessionRecord,
  string,
  UUID,
} from "@kite/protocol";
import {
  home,
  live,
  locked,
  pgid,
  processStartedMs,
  readJson,
  same,
  sha256,
  sleep,
  startTicks,
  stopped,
  tryLock,
} from "@kite/runtime";
import { listening } from "@kite/runtime/socket";
import { inspectOwner, isActive, type OwnerStatus, ownerPresent } from "./acp-owner";
import { type DelegatedInteraction, delegatedInteraction } from "./acp-state";
import {
  catalogRead,
  catalogRoot,
  catalogUnlocked,
  registryKey,
  saveCatalogUnlocked,
  sessionLock,
  stateDir,
} from "./catalog";
import {
  api,
  backendRpc,
  codexAgentStatus,
  ownerLock,
  readRegistry,
  registryPath,
  sameReference,
} from "./codex";
import { codexHistoryFiles, codexThread, setCodexArchived } from "./codex-storage";
import { type SessionTerminator, sessionTerminators } from "./deletion";
import { harnessAgents, harnessDirectory, harnessInfo } from "./harness";
import {
  hasMissingNativeContext,
  inspectHistoryTail,
  isRecordedOwnerLive,
  readStateFile,
  sanitizeErrorObject,
  socketListening,
} from "./harness-recovery";
import { historyFiles, historyStamp, questionRecords } from "./history";
import { nativeHistoryFile } from "./native-history";
import { pruneRetiredOwner, sessionForUpdate } from "./retired-owner";
import { codexSubagents } from "./subagents";
import {
  isCodexForegroundProcess,
  isDirectCodexHandle,
  isHerdrCoreHandle,
  isIdleShellProcessInfo,
  isValidOwnerHandle,
} from "./terminal-backend";
import { type GitWorkspaceSummary, sessionGitWorkspace } from "./worktrees";

export interface LifecycleFact {
  session_id: string;
  pane: string;
  owner: OwnerIdentity;
  reference: SessionRecord["reference"];
  archived: boolean;
  idle: boolean;
  persisted: boolean;
  activity: string;
  last_activity_ms: number;
  foreground_pid: number | null;
}
function unlinkQuiet(path?: string): void {
  if (!path) return;
  try {
    unlinkSync(path);
  } catch {
    /* already absent or non-removable */
  }
}

function scopeHasStoppedProcess(budgetUnit?: string): boolean {
  if (
    process.platform !== "linux" ||
    !budgetUnit ||
    !/^kite-agent-\d+-\d+\.scope$/.test(budgetUnit)
  )
    return false;
  try {
    const selfCg = readFileSync("/proc/self/cgroup", "utf8").trim().replace(/^0::/, "");
    const marker = selfCg.indexOf("/app.slice/");
    const manager =
      marker >= 0
        ? selfCg.slice(0, marker)
        : `/user.slice/user-${process.getuid?.() ?? 0}.slice/user@${process.getuid?.() ?? 0}.service`;
    const procsFile = join(
      "/sys/fs/cgroup",
      manager,
      "kite.slice",
      SLICE,
      budgetUnit,
      "cgroup.procs",
    );
    if (!existsSync(procsFile)) return false;
    for (const line of readFileSync(procsFile, "utf8").trim().split(/\s+/)) {
      const pid = Number(line);
      if (Number.isSafeInteger(pid) && pid > 1 && stopped(pid)) return true;
    }
  } catch {
    /* ignore unreadable cgroup */
  }
  return false;
}

function exitedOrPaused(pid: number): boolean {
  try {
    return stopped(pid);
  } catch (error) {
    // The foreground process can exit between the Core snapshot and /proc.
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return true;
    throw error;
  }
}
export async function codexLifecycleFact(
  record: SessionRecord,
  binary: string,
  knownAgents?: ObjectValue[],
): Promise<LifecycleFact> {
  const pane = record.pane_id;
  check(pane, "missing pane");
  const owner = readRegistry(pane),
    agents = knownAgents ?? array((await api(binary, "agent.list", {})).agents).map(object),
    agent = agents.find(
      (a) => a.pane_id === pane && !(isHerdrCoreHandle(pane) && !a.agent && !a.launch_pending),
    );
  let paneMissing = false;
  let front: ObjectValue[] = [];
  let shell = false;
  if (isDirectCodexHandle(pane)) {
    paneMissing = true;
  } else {
    try {
      const p = object((await api(binary, "pane.process_info", { pane_id: pane })).process_info);
      front = array(p.foreground_processes).map(object);
      shell = isIdleShellProcessInfo(p);
    } catch (error) {
      if (error instanceof Error && error.message.includes("not_found")) {
        paneMissing = true;
      } else {
        throw error;
      }
    }
  }
  const first = front[0],
    firstPid = Number(first?.pid),
    remote =
      !paneMissing &&
      Boolean(startTicks(firstPid)) &&
      front.length === 1 &&
      Boolean(first && isCodexForegroundProcess(first, firstPid)) &&
      array(first?.argv).includes("--remote") &&
      array(first?.argv).includes(`unix://${owner.socket}`);
  const loaded = array(object(await backendRpc(pane, "thread/loaded/list", {}, 2000)).data).map(
    string,
  );
  check(loaded.length <= 64, "loaded thread capacity exceeded");
  // Input readiness is not an activity fact. Discovery also clears the thread
  // reference after unload; the verified owner can still be idle and restorable.
  // When Herdr has closed/rebuilt the pane (`pane_not_found`), rely on the
  // authoritative app-server thread state and scope pause check rather than
  // letting the detached owner leak forever.
  const idle =
    (paneMissing && !agent && !scopeHasStoppedProcess(owner.budget_unit)) ||
    (!paneMissing && !agent && shell) ||
    Boolean(
      agent &&
        agent.agent === "codex" &&
        (sameReference(agent, record) || loaded.length === 0) &&
        ["idle", "done"].includes(String(agent.agent_status)) &&
        remote &&
        !exitedOrPaused(Number(first?.pid)),
    );
  const statuses: string[] = [],
    histories: Json[] = [],
    mtimes: number[] = [];
  const inspect = (thread: string) => {
    const files = [...codexHistoryFiles(thread), ...codexHistoryFiles(thread, true)];
    if (files.length === 1 && files[0]) {
      const s = statSync(files[0], { bigint: true });
      if (!s.size) return;
      histories.push([thread, Number(s.dev), Number(s.ino), Number(s.size), Number(s.mtimeNs)]);
      mtimes.push(Number(s.mtimeNs / 1000000n));
    }
  };
  for (const thread of loaded) {
    check(UUID.test(thread), "invalid loaded thread identity");
    const value = object(
      object(await backendRpc(pane, "thread/read", { threadId: thread, includeTurns: false }, 2000))
        .thread,
    );
    check(value.id === thread, "loaded thread identity changed");
    statuses.push(String(object(value.status).type));
    inspect(thread);
  }
  const hasReference = record.reference?.kind === "id" && UUID.test(record.reference.value);
  let missingRefFiles = false;
  if (!loaded.length && hasReference && record.reference) {
    const refFiles = [
      ...codexHistoryFiles(record.reference.value),
      ...codexHistoryFiles(record.reference.value, true),
    ];
    missingRefFiles = refFiles.length === 0;
    inspect(record.reference.value);
  }
  const startedMs = processStartedMs(owner.start_ticks),
    lastOpen = owner.last_open_ms ?? startedMs;
  // Persistence rules:
  // - Loaded threads must each have a non-empty history file on disk.
  // - Empty/failed archived sessions or subtasks with `reference=null` and `loaded=[]`
  //   hold no unpersisted state and are safe to reclaim.
  // - Unloaded sessions with a bound reference require a non-empty history file while the
  //   pane still exists; only if the pane is gone (`pane_not_found`) and no rollout file
  //   remains on disk (externally pruned) is the unloaded owner considered safely persisted.
  const persisted =
    loaded.length > 0
      ? histories.length === loaded.length
      : !hasReference
        ? true
        : histories.length === 1 || (paneMissing && !agent && missingRefFiles);
  return {
    session_id: record.id,
    pane,
    owner,
    reference: record.reference ?? null,
    archived: Boolean(record.archived),
    idle:
      idle &&
      statuses.every((s) => s === "idle") &&
      (!loaded.length || loaded.includes(record.reference?.value || "")),
    persisted,
    activity: sha256(JSON.stringify([lastOpen, [...loaded].sort(), histories.sort()])),
    last_activity_ms: Math.max(lastOpen, ...mtimes),
    foreground_pid: remote ? Number(first?.pid) : null,
  };
}
/** Every managed provider proves its own durable context and owns its release mechanism. */
export interface HarnessLifecycle {
  snapshot(record: SessionRecord, agents?: ObjectValue[]): Promise<LifecycleFact>;
  ownerLock(record: SessionRecord): string;
  sharesOwner(record: SessionRecord, owner: OwnerIdentity, other: SessionRecord): boolean;
  release(record: SessionRecord, expected: LifecycleFact): Promise<Json>;
}
export async function managedLifecycleFact(record: SessionRecord): Promise<LifecycleFact> {
  const ref = record.reference;
  check(
    isManagedProvider(record.provider) &&
      ref?.source === "kite:harness" &&
      ref.agent === record.provider &&
      ref.kind === "id",
    "unmanaged harness reference",
  );
  const path = harnessDirectory(ref.value),
    info = harnessInfo(readJson(join(path, "session.json"))),
    state = object(readJson(join(path, "state.json"))),
    pid = Number(state.pid),
    ticks = string(state.start_ticks);
  check(
    info.id === record.id &&
      info.thread === ref.value &&
      info.provider === record.provider &&
      startTicks(pid) === ticks,
    "harness owner identity changed",
  );
  const pane = record.pane_id;
  check(pane, "missing harness pane");
  const owner: OwnerIdentity = {
      pane,
      pid,
      start_ticks: ticks,
      ...(process.platform === "linux" ? { budget_unit: scopeName(pane, pid, ticks) } : {}),
    },
    histories: Json[] = [],
    mtimes: number[] = [];
  for (const name of ["history.jsonl", "native.json", "queued.json"]) {
    const file = join(path, name);
    if (existsSync(file)) {
      const stat = statSync(file, { bigint: true });
      histories.push([
        name,
        Number(stat.dev),
        Number(stat.ino),
        Number(stat.size),
        Number(stat.mtimeNs),
      ]);
      mtimes.push(Number(stat.mtimeNs / 1000000n));
    }
  }
  const queued = join(path, "queued.json"),
    context = join(path, "native.json"),
    historyPath = join(path, "history.jsonl"),
    queueEmpty = !existsSync(queued) || same(readJson(queued, 36 * 1024 * 1024), []);
  const saved = existsSync(context) ? readJson(context, RPC_LIMIT) : null;
  const hasContext = Array.isArray(saved)
    ? saved.length > 0
    : saved && typeof saved === "object"
      ? Object.keys(saved).length > 0
      : Boolean(saved);
  const missingNativeContext = hasMissingNativeContext(path, state);
  const empty = !missingNativeContext && state.status === "idle" && !existsSync(historyPath);
  const savedObj =
    saved && typeof saved === "object" && !Array.isArray(saved) ? object(saved) : undefined;
  const antigravityNoNativeHistory =
    !missingNativeContext &&
    record.provider === "antigravity" &&
    state.protocol === 2 &&
    queueEmpty &&
    ["idle", "cancelled", "failed"].includes(String(state.status)) &&
    state.last_turn_status !== "completed" &&
    state.native_delivered === false &&
    ((!existsSync(context) && state.native_created === false) ||
      (hasContext && savedObj?.hasHistory === false && savedObj?.restorable === false));
  const restorable = missingNativeContext
    ? false
    : record.provider === "antigravity" || record.provider === "pi"
      ? empty || antigravityNoNativeHistory || (hasContext && savedObj?.restorable === true)
      : existsSync(context)
        ? hasContext
        : empty;
  return {
    session_id: record.id,
    pane,
    owner,
    reference: ref,
    archived: Boolean(record.archived),
    idle:
      state.protocol === 2 &&
      ["idle", "done", "failed", "cancelled"].includes(String(state.status)) &&
      queueEmpty,
    persisted: restorable && queueEmpty,
    activity: sha256(JSON.stringify([state, histories.sort()])),
    last_activity_ms: Math.max(0, ...mtimes),
    foreground_pid: null,
  };
}
const changed = (a: LifecycleFact, b: LifecycleFact) =>
  ["owner", "reference", "activity"].some((k) => !same(object(json(a))[k], object(json(b))[k]));
async function releaseCodex(
  record: SessionRecord,
  fresh: LifecycleFact,
  binary: string,
): Promise<Json> {
  const owner = fresh.owner,
    pane = fresh.pane,
    no = (reason: string) => ({ reclaimed: false, reason });
  if (fresh.foreground_pid !== null) {
    const pid = fresh.foreground_pid,
      ticks = startTicks(pid);
    check(ticks, "foreground process identity unavailable");
    if (stopped(pid)) return no("foreground_paused");
    process.kill(pid, "SIGTERM");
    const deadline = Date.now() + 4000;
    while (live(pid, ticks) && Date.now() < deadline) await sleep(50);
    if (live(pid, ticks)) return no("foreground_still_connected");
  }
  let after = await codexLifecycleFact(record, binary);
  if (fresh.foreground_pid !== null && !changed(after, fresh) && !after.idle && after.persisted) {
    // Core updates agent.list asynchronously after the foreground process exits.
    const settleDeadline = Date.now() + 2000;
    while (
      !changed(after, fresh) &&
      !after.idle &&
      after.persisted &&
      Date.now() < settleDeadline
    ) {
      await sleep(100);
      after = await codexLifecycleFact(record, binary);
    }
  }
  if (changed(after, fresh) || !after.idle || !after.persisted) return no("activity_changed");
  if (!same(readRegistry(pane), owner) || pgid(owner.pid) !== owner.pid) return no("owner_changed");
  if (owner.budget_unit) await stopOwner(owner);
  else process.kill(-owner.pid, "SIGTERM");
  const deadline = Date.now() + 4000;
  while (live(owner.pid, owner.start_ticks) && Date.now() < deadline) await sleep(50);
  if (live(owner.pid, owner.start_ticks)) return no("owner_still_running");
  if (same(readJson(registryPath(pane)), owner)) {
    unlinkSync(registryPath(pane));
    unlinkQuiet(owner.socket);
  }
  return { reclaimed: true, session_id: record.id };
}
export function lifecycleAdapters(binary: string): Partial<Record<Provider, HarnessLifecycle>> {
  const managed: HarnessLifecycle = {
    snapshot: managedLifecycleFact,
    ownerLock: (record) => {
      check(record.reference, "missing harness reference");
      return join(harnessDirectory(record.reference.value), "owner.lock");
    },
    sharesOwner: (record, _owner, other) => same(other.reference, record.reference),
    release: async (record, expected) => {
      const fresh = await managedLifecycleFact(record);
      if (changed(fresh, expected) || !fresh.idle || !fresh.persisted)
        return { reclaimed: false, reason: "activity_changed" };
      const owner = fresh.owner;
      check(startTicks(owner.pid) === owner.start_ticks, "harness owner changed before release");
      if (process.platform === "darwin") {
        check(pgid(owner.pid) === owner.pid, "harness process group identity changed");
        process.kill(-owner.pid, "SIGTERM");
        const deadline = Date.now() + 4000;
        while (live(owner.pid, owner.start_ticks) && Date.now() < deadline) await sleep(50);
        return { reclaimed: !live(owner.pid, owner.start_ticks), session_id: record.id };
      }
      const cgroup = readFileSync(`/proc/${owner.pid}/cgroup`, "utf8").trim();
      check(
        owner.budget_unit && cgroup.endsWith(`/kite-agents.slice/${owner.budget_unit}`),
        "harness owner is outside its managed scope",
      );
      await reclaimCache(owner.budget_unit);
      await killScope(owner.budget_unit);
      return { reclaimed: true, session_id: record.id };
    },
  };
  return {
    codex: {
      snapshot: (record, agents) => codexLifecycleFact(record, binary, agents),
      ownerLock: (record) => {
        check(record.pane_id, "missing pane");
        return ownerLock(record.pane_id);
      },
      sharesOwner: (_record, owner, other) => {
        if (!other.pane_id) return false;
        try {
          const alias = readRegistry(other.pane_id);
          return alias.pid === owner.pid && alias.start_ticks === owner.start_ticks;
        } catch {
          return false;
        }
      },
      release: (record, expected) => releaseCodex(record, expected, binary),
    },
    dsh: managed,
    ply: managed,
    antigravity: managed,
    pi: managed,
  };
}
export async function lifecycleFact(
  record: SessionRecord,
  binary: string,
  agents?: ObjectValue[],
): Promise<LifecycleFact> {
  const adapter = lifecycleAdapters(binary)[record.provider];
  check(adapter, "unsupported lifecycle provider");
  return adapter.snapshot(record, agents);
}
export async function lifecycleFacts(binary: string): Promise<Json> {
  const records = (await catalogRead()).sessions,
    adapters = lifecycleAdapters(binary),
    facts: LifecycleFact[] = [];
  let agents: ObjectValue[] = [];
  try {
    agents = array((await api(binary, "agent.list", {})).agents).map(object);
  } catch {
    /* managed harnesses do not depend on Herdr availability */
  }
  for (const record of records) {
    const adapter = adapters[record.provider];
    if (!adapter || !record.pane_id) continue;
    try {
      facts.push(await adapter.snapshot(record, agents));
    } catch {
      /* unavailable facts never authorize stopping */
    }
  }
  return json({ facts });
}
/** Sync native archive state only after any Kite owner has been released. */
export async function archiveReleasedCodex(binary: string): Promise<Json> {
  const result = { archived: 0, failed: 0 };
  const { sessions } = await catalogRead();
  const candidates = sessions.filter((record) => {
    const thread = codexThread(record);
    return record.archived && thread && codexHistoryFiles(thread).length > 0;
  });
  if (!candidates.length) return result;

  const agents = array((await api(binary, "agent.list", {})).agents).map(object);
  const deadline = Date.now() + 8000;
  for (const candidate of candidates) {
    if (Date.now() >= deadline) break;
    const { id } = candidate;
    try {
      const archived = await locked(
        sessionLock(id),
        () =>
          locked(
            join(catalogRoot(), "sessions.lock"),
            async () => {
              const latest = catalogUnlocked().sessions;
              const record = latest.find((r) => r.id === id);
              const thread = record && codexThread(record);
              if (!record?.archived || !thread || thread !== codexThread(candidate)) return false;
              if (latest.some((r) => r.id !== id && codexThread(r) === thread)) return false;
              if (record.pane_id && hasSavedOwner(record.pane_id)) return false;
              if (
                agents.some(
                  (a) =>
                    !(isHerdrCoreHandle(String(a.pane_id)) && !a.agent && !a.launch_pending) &&
                    (sameReference(a, record) ||
                      (record.pane_id && a.pane_id === record.pane_id) ||
                      (record.terminal_id && a.terminal_id === record.terminal_id)),
                )
              )
                return false;
              return setCodexArchived(thread, true);
            },
            1000,
          ),
        1000,
      );
      if (archived) result.archived++;
    } catch {
      result.failed++;
    }
  }
  return result;
}

export async function lifecycleReap(
  expected: ObjectValue,
  binary: string,
  adapters = lifecycleAdapters(binary),
): Promise<Json> {
  const id = string(expected.session_id),
    pane = string(expected.pane);
  check(expected.reason === "archived", "invalid lifecycle request");
  const no = (reason: string) => ({ reclaimed: false, reason });
  return locked(sessionLock(id), async () => {
    const record = (await catalogRead()).sessions.find((r) => r.id === id),
      adapter = record ? adapters[record.provider] : undefined;
    if (!record || !adapter || record.pane_id !== pane) return no("record_changed");
    return locked(adapter.ownerLock(record), async () => {
      if (!record.archived) return no("unarchived");
      const fresh = await adapter.snapshot(record);
      for (const field of ["owner", "reference", "activity", "archived"] as const)
        if (!same(fresh[field], expected[field])) return no("activity_changed");
      if (!fresh.idle || !fresh.persisted) return no("not_idle_or_not_persisted");
      return locked(join(catalogRoot(), "sessions.lock"), async () => {
        const latest = catalogUnlocked().sessions,
          current = latest.find((r) => r.id === id);
        if (
          !current ||
          ["archived", "reference", "provider", "pane_id"].some((k) => !same(current[k], record[k]))
        )
          return no("record_changed");
        // All loaded work was checked above. Archived aliases retain their
        // history without pinning the runtime; any unarchived alias still does.
        if (
          latest.some(
            (r) => r.id !== id && !r.archived && adapter.sharesOwner(record, fresh.owner, r),
          )
        )
          return no("shared_owner");
        return adapter.release(record, fresh);
      });
    });
  });
}
/** Explicit release uses the same provider lifecycle proof and lock order as reclamation. */
export async function releaseRemoteSession(id: string, binary: string): Promise<void> {
  await locked(sessionLock(id), async () => {
    const record = await sessionForUpdate(id);
    check(record, "remote session unavailable");
    const adapter = lifecycleAdapters(binary)[record.provider];
    check(adapter, "unsupported lifecycle provider");
    const archive = (fresh?: LifecycleFact) =>
      locked(join(catalogRoot(), "sessions.lock"), async () => {
        const catalog = catalogUnlocked();
        const current = catalog.sessions.find((row) => row.id === id);
        check(
          current &&
            ["reference", "provider", "pane_id", "cwd"].every((key) =>
              same(current[key], record[key]),
            ),
          "session identity changed before release",
        );
        if (fresh) {
          check(
            !catalog.sessions.some(
              (row) =>
                row.id !== id && !row.archived && adapter.sharesOwner(record, fresh.owner, row),
            ),
            "owner is shared with another session",
          );
          const released = object(await adapter.release(record, fresh));
          check(released.reclaimed === true, "owner could not be released safely");
        }
        if (!current.archived) {
          current.archived = true;
          current.updated_ms = Date.now();
          saveCatalogUnlocked(catalog);
        }
      });
    if (!(await ownerPresent(record))) return archive();
    await locked(adapter.ownerLock(record), async () => {
      const fresh = await adapter.snapshot(record);
      check(
        fresh.idle && fresh.persisted,
        "owner still active or conversation has not been persisted",
      );
      await archive(fresh);
    });
  });
}

export interface ForceArchiveOptions {
  lifecycle?: Partial<Record<Provider, HarnessLifecycle>>;
  terminators?: Partial<Record<Provider, SessionTerminator>>;
  interrupt?: (record: SessionRecord, turnId: string) => Promise<void>;
  inspect?: (record: SessionRecord) => Promise<OwnerStatus>;
  present?: (record: SessionRecord) => Promise<boolean>;
  cancelTimeoutMs?: number;
}

/** Archive a session and immediately cancel/release its unshared owner while retaining history. */
export async function sessionArchiveRelease(
  id: string,
  binary: string,
  options: ForceArchiveOptions = {},
): Promise<Catalog> {
  return locked(sessionLock(id), async () => {
    const initial = await sessionForUpdate(id);
    if (!initial) return catalogRead();
    await locked(join(catalogRoot(), "sessions.lock"), () => {
      const catalog = catalogUnlocked();
      const current = catalog.sessions.find((row) => row.id === id);
      if (current && !current.archived) {
        current.archived = true;
        current.updated_ms = Date.now();
        saveCatalogUnlocked(catalog);
      }
    });
    const record = (await catalogRead()).sessions.find((row) => row.id === id);
    if (!record) return catalogRead();

    const present = options.present ?? ownerPresent;
    const inspect = options.inspect ?? inspectOwner;
    const interrupt =
      options.interrupt ??
      (async (row: SessionRecord, turnId: string) => {
        if (!row.pane_id || !row.reference) return;
        await backendRpc(
          row.pane_id,
          "turn/interrupt",
          { threadId: row.reference.value, turnId },
          4000,
        );
        if (row.provider === "codex" && UUID.test(row.reference.value)) {
          await interruptCodexSubagents(row.pane_id, row.reference.value);
        }
      });
    const cancelTimeoutMs = options.cancelTimeoutMs ?? 5000;

    if (record.provider !== "claude" && (await present(record))) {
      try {
        let status = await inspect(record);
        if (isActive(status.state) && status.activeTurnId) {
          await interrupt(record, status.activeTurnId);
          const deadline = Date.now() + cancelTimeoutMs;
          while (Date.now() < deadline && (await present(record))) {
            await sleep(100);
            try {
              status = await inspect(record);
              if (!isActive(status.state)) break;
            } catch {
              break;
            }
          }
        } else if (
          !options.interrupt &&
          record.provider === "codex" &&
          record.pane_id &&
          record.reference &&
          UUID.test(record.reference.value)
        ) {
          await interruptCodexSubagents(record.pane_id, record.reference.value);
        }
      } catch {
        // Unhealthy or unresponsive owners fall through to verified termination below.
      }

      const adapter = (options.lifecycle ?? lifecycleAdapters(binary))[record.provider];
      if (adapter && (await present(record))) {
        let shared = false;
        let reclaimed = false;
        try {
          await locked(adapter.ownerLock(record), async () => {
            if (!(await present(record))) {
              reclaimed = true;
              return;
            }
            const fresh = await adapter.snapshot(record);
            if (!fresh.idle || !fresh.persisted) return;
            await locked(join(catalogRoot(), "sessions.lock"), async () => {
              const catalog = catalogUnlocked();
              const current = catalog.sessions.find((row) => row.id === id);
              if (
                !current ||
                !current.archived ||
                ["reference", "provider", "pane_id", "cwd"].some(
                  (key) => !same(current[key], record[key]),
                )
              )
                return;
              if (
                catalog.sessions.some(
                  (row) =>
                    row.id !== id &&
                    !row.archived &&
                    adapter.sharesOwner(current, fresh.owner, row),
                )
              ) {
                shared = true;
                return;
              }
              const released = object(await adapter.release(current, fresh));
              reclaimed = released.reclaimed === true;
            });
          });
        } catch {
          // Fall through to verified non-shared termination if graceful release cannot complete.
        }
        if (shared || reclaimed) return catalogRead();
      }
    }

    const terminator = (options.terminators ?? sessionTerminators(binary))[record.provider];
    const shouldTerminate =
      Boolean(terminator && record.pane_id) &&
      (record.provider === "claude" || (await present(record)));
    if (terminator && record.pane_id && shouldTerminate) {
      await locked(terminator.ownerLock(record), () =>
        locked(join(catalogRoot(), "sessions.lock"), async () => {
          const catalog = catalogUnlocked();
          const current = catalog.sessions.find((row) => row.id === id);
          if (
            !current ||
            !current.archived ||
            !current.pane_id ||
            ["reference", "provider", "pane_id", "cwd"].some(
              (key) => !same(current[key], record[key]),
            )
          )
            return;
          const peers = catalog.sessions.filter((row) => row.id !== id);
          const activePeers = peers.filter((row) => !row.archived);
          if (
            activePeers.some((row) => current.reference && same(current.reference, row.reference))
          )
            return;
          const shared = activePeers.filter(
            (row) =>
              (current.pane_id && row.pane_id === current.pane_id) ||
              terminator.sharesOwner(current, row),
          );
          const detached = shared.length > 0 && (await terminator.isDetached?.(current, shared));
          if (shared.length > 0 && !detached) return;
          if (!detached) await terminator.terminate(current, peers);
        }),
      );
    }

    return catalogRead();
  });
}
const CLAUDE_TAIL_LIMIT = 1024 * 1024;

function replaceManagedTerminalControl(
  controls: string,
  turnId: string,
  status: "done" | "failed" | "cancelled",
  error?: unknown,
): string {
  const sanitizedError = status !== "done" ? sanitizeErrorObject(error, 512) : undefined;
  const terminal = JSON.stringify({
    type: "event_msg",
    payload: {
      type: status === "cancelled" ? "task_aborted" : "task_complete",
      turn_id: turnId,
      failed: status !== "done",
      ...(sanitizedError ? { error: sanitizedError } : {}),
    },
  });
  const kept = controls.split("\n").filter((line) => {
    if (!line.trim()) return false;
    try {
      const parsed = object(JSON.parse(line) as unknown);
      if (parsed.type === "event_msg") {
        const payload = object(parsed.payload);
        if (
          ["task_complete", "task_aborted"].includes(String(payload.type)) &&
          String(payload.turn_id) === turnId
        ) {
          return false;
        }
      }
    } catch {
      /* keep unrecognized non-terminal lines untouched */
    }
    return true;
  });
  kept.push(terminal);
  return `${kept.join("\n")}\n`;
}

function claudeAskQuestionState(file: string): {
  controls: string;
  interaction?: DelegatedInteraction;
} {
  const fd = openSync(file, "r");
  let raw = "";
  try {
    const info = fstatSync(fd);
    const start = Math.max(0, info.size - CLAUDE_TAIL_LIMIT);
    const size = info.size - start;
    if (size <= 0) return { controls: "" };
    const buf = Buffer.alloc(size);
    const n = readSync(fd, buf, 0, size, start);
    raw = buf.subarray(0, n).toString("utf8");
    if (start > 0) {
      const nl = raw.indexOf("\n");
      raw = nl >= 0 ? raw.slice(nl + 1) : "";
    }
  } finally {
    closeSync(fd);
  }
  const pending = new Map<string, { id: string; questions: ObjectValue[] }>();
  for (const line of raw.split("\n")) {
    if (!line.trim()) continue;
    let row: ObjectValue;
    try {
      row = object(JSON.parse(line) as unknown);
    } catch {
      continue;
    }
    if (row.type === "assistant") {
      const msg = row.message && typeof row.message === "object" ? object(row.message) : undefined;
      const content = Array.isArray(msg?.content) ? msg.content : [];
      for (const entry of content) {
        if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue;
        const block = object(entry);
        if (
          block.type !== "tool_use" ||
          block.name !== "AskUserQuestion" ||
          typeof block.id !== "string" ||
          !block.id ||
          block.id.length > 128
        )
          continue;
        const input =
          block.input && typeof block.input === "object" && !Array.isArray(block.input)
            ? object(block.input)
            : undefined;
        const rawQuestions = Array.isArray(input?.questions) ? input.questions : [];
        const normalized: ObjectValue[] = [];
        for (const q of rawQuestions.slice(0, 12)) {
          if (!q || typeof q !== "object" || Array.isArray(q)) continue;
          const qObj = object(q);
          const title = optionalString(qObj.question || qObj.title).trim();
          if (!title || title.length > 4096) continue;
          let options: string[] | undefined;
          if (Array.isArray(qObj.options)) {
            options = qObj.options
              .slice(0, 32)
              .map((opt) => {
                if (typeof opt === "string") return opt.trim();
                if (opt && typeof opt === "object" && !Array.isArray(opt))
                  return optionalString(object(opt).label || object(opt).value).trim();
                return "";
              })
              .filter((label) => label.length > 0 && label.length <= 2048);
            if (!options.length) options = undefined;
          }
          normalized.push({
            question: title,
            ...(options ? { options } : {}),
            ...(qObj.multiSelect === true || qObj.is_multi_select === true
              ? { is_multi_select: true }
              : {}),
          });
        }
        if (normalized.length > 0) pending.set(block.id, { id: block.id, questions: normalized });
      }
    } else if (row.type === "user") {
      const msg = row.message && typeof row.message === "object" ? object(row.message) : undefined;
      const content = msg?.content;
      if (Array.isArray(content)) {
        let hasUserText = false;
        for (const entry of content) {
          if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue;
          const block = object(entry);
          if (block.type === "tool_result" && typeof block.tool_use_id === "string") {
            pending.delete(block.tool_use_id);
          } else if (block.type === "text" && optionalString(block.text).trim()) {
            hasUserText = true;
          }
        }
        if (hasUserText) pending.clear();
      } else if (typeof content === "string" && content.trim()) {
        pending.clear();
      }
    }
  }
  if (!pending.size) return { controls: "" };
  const rows = [...pending.values()];
  const controls = `${rows
    .map((entry) =>
      JSON.stringify({
        type: "response_item",
        payload: {
          type: "function_call",
          call_id: entry.id,
          name: "ask_question",
          arguments: JSON.stringify({ questions: entry.questions }),
        },
      }),
    )
    .join("\n")}\n`;
  const latest = rows.at(-1);
  const summary = latest
    ? latest.questions
        .map((q) => optionalString(q.question))
        .filter(Boolean)
        .join("\n")
        .slice(0, 1000)
    : "";
  return {
    controls,
    ...(latest
      ? {
          interaction: {
            kind: "question" as const,
            id: latest.id,
            ...(summary ? { question: summary } : {}),
          },
        }
      : {}),
  };
}

function normalizeNotificationStatus(
  rawStatus: unknown,
  pending: DelegatedInteraction | undefined,
  hasControlQuestion: boolean,
): string {
  if (pending?.kind === "approval") return "blocked";
  if (pending?.kind === "question") return "question";
  const raw = optionalString(rawStatus) || "idle";
  if (raw === "waiting_approval" || raw === "needs_attention") return "blocked";
  if (raw === "waiting_question" || raw === "waiting_for_input" || raw === "question") {
    return hasControlQuestion ? "question" : "blocked";
  }
  return raw;
}

export async function sessionAgents(
  binary: string,
  records: SessionRecord[],
  tolerateTerminalFailure = false,
) {
  const terminalAgents =
    binary === "none"
      ? Promise.resolve([])
      : api(binary, "agent.list", {}).then((result) => array(result.agents).map(object));
  const [terminal, harness] = await Promise.all([
    tolerateTerminalFailure ? terminalAgents.catch(() => []) : terminalAgents,
    harnessAgents(records),
  ]);
  return { terminal, harness };
}

// session-facts also covers archived owners and supplies workspace details
// to the client. The node's notification-facts scan needs only user events.
export interface WorkspaceObservation {
  records: SessionRecord[];
  agents: ObjectValue[];
  history: Record<string, string>;
  historyTarget: string | undefined;
  historySource?: { file: string; reference: NonNullable<SessionRecord["reference"]> };
}

export async function notificationFacts(
  binary: string,
  forSessions = false,
  observation?: WorkspaceObservation,
) {
  const records = observation?.records ?? (await catalogRead()).sessions;
  const inventory = observation ? undefined : await sessionAgents(binary, records, true);
  const agents = observation?.agents ?? [
    ...(inventory?.terminal ?? []),
    ...(inventory?.harness ?? []),
  ];
  const facts: ObjectValue[] = [],
    gitMemo = new Map<string, Promise<GitWorkspaceSummary | undefined>>();
  const resolveGitWorkspace = async (
    cwd: string | null | undefined,
    writeLocked: boolean,
  ): Promise<GitWorkspaceSummary | undefined> => {
    if (!cwd) return undefined;
    let pending = gitMemo.get(cwd);
    if (!pending) {
      pending = sessionGitWorkspace(cwd, false).catch(() => undefined);
      gitMemo.set(cwd, pending);
    }
    const base = await pending;
    return base ? { ...base, write_locked: writeLocked } : undefined;
  };
  for (const record of records) {
    // Children report every interaction and outcome to their immediate
    // parent via ACP. They never feed the user's notification journal.
    if (!forSessions && (record.archived || record.delegation?.parent)) continue;
    let agent = agents.find(
      (a) =>
        sameReference(a, record) ||
        (!record.reference &&
          Boolean(record.terminal_id) &&
          a.terminal_id === record.terminal_id &&
          (!a.agent || a.agent === record.provider)),
    );
    if (
      !agent &&
      record.provider === "codex" &&
      record.pane_id &&
      isDirectCodexHandle(record.pane_id) &&
      existsSync(registryPath(record.pane_id))
    ) {
      try {
        readRegistry(record.pane_id);
        let directStatus = "idle";
        const threadId = codexThread(record);
        if (threadId) {
          try {
            const read = object(
              object(
                await backendRpc(
                  record.pane_id,
                  "thread/read",
                  { threadId, includeTurns: false },
                  1500,
                ),
              ).thread,
            );
            if (read.id === threadId && read.status) {
              directStatus = codexAgentStatus(object(read.status), "idle") ?? "idle";
            }
          } catch {
            /* preserve idle default when direct thread read is temporarily unavailable */
          }
        }
        agent = {
          terminal_id: record.pane_id,
          pane_id: record.pane_id,
          agent: "codex",
          agent_status: directStatus,
          state_change_seq: typeof record.updated_ms === "number" ? record.updated_ms : 0,
          launch_pending: false,
          agent_session: record.reference ? json(record.reference) : null,
        };
      } catch {
        /* stale direct Codex owner */
      }
    }
    if (
      !agent &&
      !forSessions &&
      record.reference?.source === "kite:harness" &&
      isManagedProvider(record.reference.agent)
    ) {
      try {
        const ref = record.reference;
        const dir = harnessDirectory(ref.value);
        const stateFile = readStateFile(dir);
        const state = stateFile.valid ? stateFile.value : undefined;
        const stateStatus = state ? optionalString(state.status) : "";
        if (
          state &&
          (stateStatus === "working" ||
            stateStatus === "blocked" ||
            state.interrupted_recovery === true)
        ) {
          const info = harnessInfo(readJson(join(dir, "session.json")));
          if (
            info.id === record.id &&
            info.thread === ref.value &&
            info.provider === record.provider &&
            !isRecordedOwnerLive(state, ref.value) &&
            !(await socketListening(join(dir, "owner.sock")))
          ) {
            let turnId = optionalString(state.turn_id);
            if (!turnId) {
              const tail = inspectHistoryTail(join(dir, "history.jsonl"));
              if (tail.lastBoundary?.type === "task_started") {
                turnId = tail.lastBoundary.turnId;
              }
            }
            const controls = turnId
              ? replaceManagedTerminalControl("", turnId, "cancelled", state.last_error)
              : "";
            const revision =
              typeof state.revision === "number" && Number.isSafeInteger(state.revision)
                ? state.revision + 1
                : 1;
            facts.push({
              session_id: record.id,
              title: [...record.title].slice(0, 160).join(""),
              source: `kite-harness-${ref.value}:${sha256(JSON.stringify(ref))}`,
              status: "cancelled",
              revision,
              thread: ref.value,
              controls,
              controls_known: false,
              lifecycle: true,
              ...(record.delegation ? { delegation: json(record.delegation) } : {}),
              ...(record.handoff ? { handoff: json(record.handoff) } : {}),
            });
          }
        }
      } catch {
        /* ignore unreadable harness state during passive notification scan */
      }
      continue;
    }
    const trackHistory = observation?.historyTarget === record.id;
    if ((!agent || agent.launch_pending) && !trackHistory) continue;
    let pending = delegatedInteraction(record);
    const reference = record.reference;
    const observeHistory = (file: string) => {
      if (!trackHistory || !observation || !reference) return;
      observation.history[record.id] = historyStamp(file);
      observation.historySource = { file, reference };
    };
    let controls = "",
      known = true;
    if (reference?.source === "kite:harness" && isManagedProvider(reference.agent)) {
      try {
        const dir = harnessDirectory(reference.value);
        const historyPath = join(dir, "history.jsonl");
        if (existsSync(historyPath)) {
          observeHistory(historyPath);
          if (agent) controls = (await questionRecords(historyPath)).toString();
        }
        const state = object(readJson(join(dir, "state.json")));
        const stateStatus = String(state.status);
        const terminalStatus: "done" | "failed" | "cancelled" | undefined =
          stateStatus === "done" || stateStatus === "failed" || stateStatus === "cancelled"
            ? stateStatus
            : stateStatus === "idle"
              ? state.last_turn_status === "completed"
                ? "done"
                : state.last_turn_status === "failed"
                  ? "failed"
                  : state.last_turn_status === "interrupted"
                    ? "cancelled"
                    : undefined
              : undefined;
        if (typeof state.turn_id === "string" && state.turn_id && terminalStatus) {
          controls = replaceManagedTerminalControl(
            controls,
            state.turn_id,
            terminalStatus,
            state.last_error,
          );
        }
      } catch {
        known = false;
      }
    }
    if (reference?.agent === "codex") {
      try {
        const codexHome = process.env.CODEX_HOME || join(home(), ".codex");
        const activeRoot = join(codexHome, "sessions");
        const archivedRoot = join(codexHome, "archived_sessions");
        let file: string | undefined;
        if (reference.kind === "id" && UUID.test(reference.value)) {
          const sources = existsSync(activeRoot) ? historyFiles(activeRoot, reference.value) : [];
          check(sources.length <= 1, "ambiguous source");
          file = sources[0];
          if (!file && forSessions && existsSync(archivedRoot)) {
            const archivedSources = historyFiles(archivedRoot, reference.value);
            check(archivedSources.length <= 1, "ambiguous source");
            file = archivedSources[0];
          }
        } else if (reference.kind === "path") file = reference.value;
        if (file) {
          const resolvedFile = realpathSync(file);
          const underActive =
            existsSync(activeRoot) && resolvedFile.startsWith(`${realpathSync(activeRoot)}/`);
          const underArchived =
            forSessions &&
            existsSync(archivedRoot) &&
            resolvedFile.startsWith(`${realpathSync(archivedRoot)}/`);
          check(
            (underActive || underArchived) && file.endsWith(".jsonl"),
            "invalid history source",
          );
          observeHistory(resolvedFile);
          if (agent) controls = (await questionRecords(file)).toString();
        } else if (
          trackHistory &&
          observation &&
          reference.kind === "id" &&
          UUID.test(reference.value)
        ) {
          const native = await nativeHistoryFile(reference.value).catch(() => null);
          if (native) observeHistory(native);
        }
      } catch {
        known = false;
      }
    }
    if (reference?.agent === "claude") {
      try {
        const claudeRoot = process.env.CLAUDE_CONFIG_DIR || join(home(), ".claude");
        let file: string | undefined;
        if (reference.kind === "path") file = reference.value;
        else if (reference.kind === "id" && UUID.test(reference.value)) {
          const projectsDir = join(claudeRoot, "projects");
          if (existsSync(projectsDir)) {
            const matches = Array.from(
              new Bun.Glob(`**/${reference.value}.jsonl`).scanSync({
                cwd: projectsDir,
                absolute: true,
                onlyFiles: true,
              }),
            );
            check(matches.length <= 1, "ambiguous source");
            file = matches[0];
          }
        }
        if (file) {
          check(
            existsSync(claudeRoot) &&
              realpathSync(file).startsWith(`${realpathSync(claudeRoot)}/`) &&
              file.endsWith(".jsonl"),
            "invalid history source",
          );
          observeHistory(file);
          if (agent) {
            const claudeState = claudeAskQuestionState(file);
            controls = claudeState.controls;
            if (!pending && claudeState.interaction) pending = claudeState.interaction;
          }
        }
      } catch {
        known = false;
      }
    }
    if (!agent || agent.launch_pending) continue;
    const hasControlQuestion =
      controls.includes('"ask_question"') ||
      controls.includes('"Run ask_question"') ||
      controls.includes('"request_user_input_async"');
    // Only the session list consumes Git metadata. Notification scans run
    // independently on the host, even with no connected clients.
    const gitWorkspaceInfo = forSessions
      ? await resolveGitWorkspace(record.cwd, record.delegation?.writeLock === true)
      : undefined;
    facts.push({
      session_id: record.id,
      title: [...record.title].slice(0, 160).join(""),
      source: `${agent.terminal_id}:${sha256(JSON.stringify(reference ?? {}))}`,
      status: normalizeNotificationStatus(agent.agent_status, pending, hasControlQuestion),
      revision: agent.state_change_seq ?? 0,
      thread: reference?.value ?? "",
      controls,
      controls_known: known,
      lifecycle: isChatProvider(reference?.agent),
      ...(pending ? { interaction: json(pending) } : {}),
      ...(gitWorkspaceInfo ? { git_workspace: json(gitWorkspaceInfo) } : {}),
      ...(record.delegation ? { delegation: json(record.delegation) } : {}),
      ...(record.handoff ? { handoff: json(record.handoff) } : {}),
    });
  }
  const result = { facts };
  check(
    Buffer.byteLength(JSON.stringify(result)) <= 4 * 1024 * 1024,
    "notification facts exceed transport capacity",
  );
  return result;
}
export const hasSavedOwner = (pane: string) => existsSync(registryPath(pane));

async function interruptCodexSubagents(pane: string, rootThread: string): Promise<void> {
  try {
    const loaded = array(object(await backendRpc(pane, "thread/loaded/list", {}, 2000)).data).map(
      string,
    );
    const others = loaded.filter((id) => id !== rootThread && UUID.test(id));
    if (!others.length) return;
    const descendants = await codexSubagents(rootThread, (method, params) =>
      backendRpc(pane, method, params, 2000),
    );
    const owned = new Set(descendants.map((child) => child.id));
    for (const threadId of others) {
      if (!owned.has(threadId)) continue;
      try {
        const thread = object(
          object(await backendRpc(pane, "thread/read", { threadId, includeTurns: false }, 2000))
            .thread,
        );
        if (object(thread.status).type !== "active") continue;
        const turns = array(
          object(
            await backendRpc(
              pane,
              "thread/turns/list",
              { threadId, limit: 1, itemsView: "notLoaded", sortDirection: "desc" },
              2000,
            ),
          ).data,
        ).map(object);
        const turnId = optionalString(turns[0]?.id);
        if (turnId && turns[0]?.status === "inProgress") {
          await backendRpc(pane, "turn/interrupt", { threadId, turnId }, 2000);
        }
      } catch {
        /* best-effort subagent interrupt before scope termination */
      }
    }
  } catch {
    /* ignore unavailable backend during teardown */
  }
}

function normalizeHostLabel(value: string): string {
  const trimmed = value.trim().toLowerCase();
  const displayAt = trimmed.indexOf(" :");
  const host = displayAt > 0 ? trimmed.slice(0, displayAt).trim() : trimmed;
  return host;
}

function isLocalParentMachine(parentMachine: string, localMachine?: string): boolean {
  const target = normalizeHostLabel(parentMachine);
  if (!target) return false;
  const candidates = [hostname(), localMachine]
    .filter((v): v is string => Boolean(v?.trim()))
    .map(normalizeHostLabel);
  return candidates.includes(target);
}

/**
 * Host-side self-healing cascade: stop and archive local delegated child sessions whose
 * parent session on this same host is already archived or deleted (leaves-first).
 */
export async function cascadeArchivedLocalChildren(
  binary: string,
  localMachine?: string,
  release: (id: string) => Promise<unknown> = (id) => sessionArchiveRelease(id, binary),
): Promise<{ cascaded: number; failed: number }> {
  const result = { cascaded: 0, failed: 0 };
  const sessions = (await catalogRead()).sessions;
  const byId = new Map(sessions.map((row) => [row.id, row]));
  const deletedDir = join(catalogRoot(), "deleted-sessions");

  const localParentOf = (row: SessionRecord): string | undefined => {
    const parent = row.delegation?.parent;
    if (!parent || !isLocalParentMachine(parent.machine, localMachine)) return undefined;
    if (parent.sessionId === row.id) return undefined;
    const found = byId.get(parent.sessionId);
    if (found) {
      if (parent.provider && found.provider !== parent.provider) return undefined;
      return found.id;
    }
    // Check explicit local deletion marker so deleting a local parent also stops children.
    if (
      /^[A-Za-z0-9_-]{1,128}$/.test(parent.sessionId) &&
      existsSync(join(deletedDir, `id-${parent.sessionId}`))
    ) {
      return parent.sessionId;
    }
    return undefined;
  };

  // Mark every local session whose ancestor on this host is archived or explicitly deleted.
  const doomed = new Map<string, number>(); // session_id -> depth from nearest dead/archived ancestor
  const resolveDepth = (id: string, seen: Set<string>): number | undefined => {
    if (doomed.has(id)) return doomed.get(id);
    if (seen.has(id) || seen.size > 32) return undefined;
    const row = byId.get(id);
    if (!row) return undefined;
    const parentId = localParentOf(row);
    if (!parentId) return undefined;
    const parentRow = byId.get(parentId);
    if (!parentRow || parentRow.archived) {
      doomed.set(id, 1);
      return 1;
    }
    seen.add(id);
    const parentDepth = resolveDepth(parentId, seen);
    if (parentDepth !== undefined) {
      const depth = parentDepth + 1;
      doomed.set(id, depth);
      return depth;
    }
    return undefined;
  };

  for (const row of sessions) {
    if (!row.archived) resolveDepth(row.id, new Set());
  }

  // Stop deepest descendants (leaves) first.
  const ordered = [...doomed.entries()]
    .filter(([id]) => byId.get(id)?.archived !== true)
    .sort((a, b) => b[1] - a[1]);

  for (const [id] of ordered) {
    try {
      await release(id);
      result.cascaded++;
    } catch {
      result.failed++;
    }
  }
  return result;
}

/**
 * Clean dead Codex registry/socket files and safely reclaim live orphaned Codex owners
 * that are no longer referenced by any session in the catalog.
 */
export async function reapOrphanedCodexOwners(
  binary: string,
  runtimeDir?: string,
): Promise<{ reclaimed: number; pruned_registries: number; failed: number }> {
  const result = { reclaimed: 0, pruned_registries: 0, failed: 0 };
  const dir = stateDir();
  let files: string[];
  try {
    files = readdirSync(dir).filter((f) => f.endsWith(".json"));
  } catch {
    return result;
  }

  const sessions = (await catalogRead()).sessions;
  const activeThreads = new Set(
    sessions
      .filter((r) => !r.archived)
      .map(codexThread)
      .filter((t): t is string => Boolean(t)),
  );
  const referencedSockets = new Set<string>();

  for (const file of files) {
    const full = join(dir, file);
    let parsed: ObjectValue;
    try {
      parsed = object(readJson(full));
    } catch {
      continue;
    }
    // Fail-closed: only touch valid v1 Codex owner registries.
    if (
      parsed.protocol !== 1 ||
      typeof parsed.pane !== "string" ||
      typeof parsed.pid !== "number" ||
      typeof parsed.start_ticks !== "string" ||
      typeof parsed.socket !== "string" ||
      file !== `${registryKey(parsed.pane)}.json`
    ) {
      continue;
    }
    const pane = parsed.pane;
    const pid = parsed.pid;
    const ticks = parsed.start_ticks;
    const socket = parsed.socket;
    if (!isValidOwnerHandle(pane)) {
      referencedSockets.add(socket);
      try {
        if (await pruneRetiredOwner(pane, "maintenance")) result.pruned_registries++;
      } catch {
        result.failed++;
      }
      continue;
    }
    const unlock = tryLock(ownerLock(pane));
    if (!unlock) {
      referencedSockets.add(socket);
      continue;
    }
    try {
      // Case A: Process is already dead -> prune stale registry & dead socket symlink.
      if (!live(pid, ticks)) {
        if (await listening(socket)) {
          referencedSockets.add(socket);
          continue;
        }
        unlinkQuiet(full);
        unlinkQuiet(socket);
        result.pruned_registries++;
        continue;
      }

      referencedSockets.add(socket);

      // Case B: Live owner with ZERO catalog references -> safely reap only if idle & detached.
      const freshSessions = (await catalogRead()).sessions;
      const paneReferenced = freshSessions.some((r) => r.pane_id === pane);
      if (paneReferenced) continue;

      let owner: OwnerIdentity;
      try {
        owner = readRegistry(pane);
      } catch {
        continue;
      }
      if (owner.pid !== pid || owner.start_ticks !== ticks) continue;
      if (scopeHasStoppedProcess(owner.budget_unit)) continue;

      // Ensure Herdr pane is either gone (`not_found`), direct Codex, or sitting at an idle shell.
      let paneIdleOrGone = isDirectCodexHandle(pane);
      if (!paneIdleOrGone) {
        try {
          const info = object(
            (await api(binary, "pane.process_info", { pane_id: pane })).process_info,
          );
          paneIdleOrGone = isIdleShellProcessInfo(info);
        } catch (error) {
          if (error instanceof Error && error.message.includes("not_found")) {
            paneIdleOrGone = true;
          } else {
            continue;
          }
        }
      }
      if (!paneIdleOrGone) continue;

      // Confirm app-server has no active turn and no thread owned by an unarchived session.
      const loaded = array(object(await backendRpc(pane, "thread/loaded/list", {}, 2000)).data).map(
        string,
      );
      if (loaded.length > 64 || loaded.some((t) => activeThreads.has(t))) continue;
      let allIdle = true;
      for (const threadId of loaded) {
        if (!UUID.test(threadId)) {
          allIdle = false;
          break;
        }
        const thread = object(
          object(await backendRpc(pane, "thread/read", { threadId, includeTurns: false }, 2000))
            .thread,
        );
        if (object(thread.status).type !== "idle") {
          allIdle = false;
          break;
        }
      }
      if (!allIdle) continue;

      if (owner.budget_unit) await stopOwner(owner);
      else if (pgid(owner.pid) === owner.pid) process.kill(-owner.pid, "SIGTERM");
      else continue;

      const deadline = Date.now() + 4000;
      while (live(owner.pid, owner.start_ticks) && Date.now() < deadline) await sleep(50);
      if (!live(owner.pid, owner.start_ticks)) {
        unlinkQuiet(full);
        unlinkQuiet(socket);
        referencedSockets.delete(socket);
        result.reclaimed++;
      } else {
        result.failed++;
      }
    } catch {
      result.failed++;
    } finally {
      unlock();
    }
  }

  // Sweep orphaned dead codex-*.sock symlinks under /run/user/<uid>/kite/.
  // Skip the system runtime dir when HOME is isolated (e.g. unit tests) unless explicitly passed.
  const runtimeKite =
    runtimeDir ??
    (home() === userInfo().homedir ? `/run/user/${process.getuid?.() ?? 0}/kite` : undefined);
  if (runtimeKite) {
    try {
      for (const name of readdirSync(runtimeKite)) {
        if (!/^codex-[0-9a-f]{20}\.sock$/.test(name)) continue;
        const sockPath = join(runtimeKite, name);
        if (referencedSockets.has(sockPath)) continue;
        try {
          const st = lstatSync(sockPath);
          if (st.isSymbolicLink() && !existsSync(sockPath)) {
            unlinkQuiet(sockPath);
            result.pruned_registries++;
          }
        } catch {
          /* ignore race */
        }
      }
    } catch {
      /* runtime directory absent (e.g. macOS or test temp HOME) */
    }
  }

  return result;
}

export async function lifecycleMaintain(binary: string, localMachine?: string): Promise<Json> {
  const cascade = await cascadeArchivedLocalChildren(binary, localMachine);
  const orphans = await reapOrphanedCodexOwners(binary);
  return {
    cascaded: cascade.cascaded,
    reclaimed: orphans.reclaimed,
    pruned_registries: orphans.pruned_registries,
    failed: cascade.failed + orphans.failed,
  };
}
