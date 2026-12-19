/** Explicit deletion stops the selected owner, including active work, before removing its record. */
import { existsSync, readFileSync, unlinkSync } from "node:fs";
import { join } from "node:path";
import {
  descendants,
  killScope,
  type OwnerIdentity,
  processes,
  reclaimCache,
  scopeName,
  stopOwner,
} from "@kite/platform";
import {
  array,
  type Catalog,
  check,
  isManagedProvider,
  type ObjectValue,
  object,
  optionalString,
  type Provider,
  type Reference,
  type SessionRecord,
  string,
  UUID,
} from "@kite/protocol";
import { live, locked, pgid, processArgv, readJson, same, sleep, startTicks } from "@kite/runtime";
import { listening } from "@kite/runtime/socket";
import { discardTurnProjection } from "./acp-state";
import {
  catalogRead,
  catalogRoot,
  catalogUnlocked,
  markSessionDeleted,
  saveCatalogUnlocked,
  sessionLock,
} from "./catalog";
import { api, backendRpc, ownerLock, readRegistry, registryPath, sameReference } from "./codex";
import { codexThread } from "./codex-storage";
import { harnessDirectory, harnessInfo, newHarnessThread } from "./harness";
import {
  hasLiveHarnessProcess,
  isRecordedOwnerLive,
  readStateFile,
  socketListening,
} from "./harness-recovery";
import { sessionForUpdate } from "./retired-owner";
import {
  detectTerminalBackend,
  isDirectCodexHandle,
  isShellForegroundName,
  knownHcProvider,
} from "./terminal-backend";

export interface SessionTerminator {
  ownerLock(record: SessionRecord): string;
  sharesOwner(record: SessionRecord, other: SessionRecord): boolean;
  isDetached?(record: SessionRecord, peers: SessionRecord[]): Promise<boolean>;
  terminate(record: SessionRecord, peers: SessionRecord[]): Promise<Reference | undefined>;
}
async function detachedCodex(record: SessionRecord, peers: SessionRecord[]): Promise<boolean> {
  const thread = codexThread(record);
  if (!thread) return false;
  const pane = string(record.pane_id),
    owner = readRegistry(pane),
    loaded = array(object(await backendRpc(pane, "thread/loaded/list", {}, 2000)).data).map(string);
  // A reused pane is not evidence that this saved thread still owns its backend.
  // Only leave the backend running when every loaded thread belongs to a shared peer.
  if (
    !loaded.length ||
    loaded.length > 64 ||
    loaded.includes(thread) ||
    !loaded.every((id) => peers.some((peer) => codexThread(peer) === id))
  )
    return false;
  const current = object(
    object(await backendRpc(pane, "thread/read", { threadId: thread, includeTurns: false }, 2000))
      .thread,
  );
  check(same(readRegistry(pane), owner), "session backend identity changed");
  return current.id === thread && object(current.status).type === "notLoaded";
}
function cleanupStaleSocket(socket?: string): void {
  if (!socket) return;
  try {
    unlinkSync(socket);
  } catch {
    /* best-effort cleanup (also removes broken symlinks) after verified owner stop */
  }
}

function codexParentThreadId(thread: ObjectValue): string | undefined {
  const direct = optionalString(thread.parentThreadId);
  if (direct && UUID.test(direct)) return direct;
  const source = thread.source && typeof thread.source === "object" ? object(thread.source) : {};
  const sub = source.subAgent && typeof source.subAgent === "object" ? object(source.subAgent) : {};
  const spawn =
    sub.thread_spawn && typeof sub.thread_spawn === "object" ? object(sub.thread_spawn) : {};
  const spawned = optionalString(spawn.parent_thread_id);
  return spawned && UUID.test(spawned) ? spawned : undefined;
}

async function verifyOwnedCodexThreads(
  pane: string,
  rootThread: string | undefined,
  loaded: string[],
  peers: SessionRecord[],
): Promise<boolean> {
  if (!loaded.length) return true;
  if (loaded.length === 1 && (!rootThread || loaded[0] === rootThread)) return true;
  if (!rootThread || !loaded.includes(rootThread)) return false;
  // Never treat a backend as exclusively owned if any loaded thread belongs to another session.
  const peerThreads = new Set(peers.map(codexThread).filter((id): id is string => Boolean(id)));
  if (loaded.some((id) => peerThreads.has(id))) return false;
  // Inspect ancestry via read-only `thread/read` (avoids `thread/list` scans and works
  // identically against minimal protocol peers).
  const parents = new Map<string, string | undefined>();
  const readParent = async (threadId: string): Promise<string | undefined> => {
    if (parents.has(threadId)) return parents.get(threadId);
    const info = object(
      object(await backendRpc(pane, "thread/read", { threadId, includeTurns: false }, 2000)).thread,
    );
    const parent = info.id === threadId ? codexParentThreadId(info) : undefined;
    parents.set(threadId, parent);
    return parent;
  };
  try {
    for (const threadId of loaded) {
      if (threadId === rootThread) continue;
      if (!UUID.test(threadId)) return false;
      let cursor: string | undefined = threadId;
      const seen = new Set<string>();
      let matched = false;
      while (cursor && seen.size < 32 && !seen.has(cursor)) {
        seen.add(cursor);
        const parent = await readParent(cursor);
        if (!parent) break;
        if (parent === rootThread) {
          matched = true;
          break;
        }
        cursor = parent;
      }
      if (!matched) return false;
    }
    return true;
  } catch {
    return false;
  }
}
function savedOwner(pane: string): OwnerIdentity | undefined {
  if (!existsSync(registryPath(pane))) return;
  const value = object(readJson(registryPath(pane)));
  check(value.pane === pane, "backend pane identity changed");
  return { ...value, pane, pid: Number(value.pid), start_ticks: string(value.start_ticks) };
}
async function waitStopped(owner: OwnerIdentity): Promise<void> {
  const deadline = Date.now() + 4000;
  while (live(owner.pid, owner.start_ticks) && Date.now() < deadline) await sleep(50);
  check(!live(owner.pid, owner.start_ticks), "session owner is still running");
}
async function stopProcessGroup(owner: OwnerIdentity): Promise<void> {
  check(
    live(owner.pid, owner.start_ticks) && pgid(owner.pid) === owner.pid,
    "session process group changed",
  );
  const known = new Map<number, string>([[owner.pid, owner.start_ticks]]);
  const members = () => {
    const table = processes(),
      roots = [...known]
        .filter(([pid, ticks]) => table.get(pid)?.started === ticks)
        .map(([pid]) => pid),
      tree = new Set(
        process.platform === "darwin" ? descendants(table, roots).map((p) => p.pid) : [],
      );
    return [...table.values()].filter(
      (p) =>
        p.uid === process.getuid?.() &&
        (process.platform === "darwin"
          ? tree.has(p.pid) || (live(owner.pid, owner.start_ticks) && pgid(p.pid) === owner.pid)
          : pgid(p.pid) === owner.pid),
    );
  };
  const remaining = members();
  check(
    remaining.some((p) => p.pid === owner.pid && p.started === owner.start_ticks),
    "session process owner changed",
  );
  for (const p of remaining) known.set(p.pid, p.started);
  process.kill(-owner.pid, "SIGTERM");
  if (process.platform === "darwin")
    for (const p of remaining) if (live(p.pid, p.started)) process.kill(p.pid, "SIGTERM");
  const deadline = Date.now() + 1500;
  while (remaining.some((p) => live(p.pid, p.started)) && Date.now() < deadline) await sleep(50);
  // A group leader can exit before its tools; track their start identities and stop those too.
  if (remaining.some((p) => live(p.pid, p.started))) {
    for (const p of members())
      if (!remaining.some((old) => old.pid === p.pid && old.started === p.started))
        remaining.push(p);
  }
  for (const p of remaining) if (live(p.pid, p.started)) process.kill(p.pid, "SIGKILL");
  for (const p of remaining)
    await waitStopped({ pane: owner.pane, pid: p.pid, start_ticks: p.started });
}
function isCodexForegroundProcess(proc: ObjectValue, pid: number): boolean {
  if (proc.pid !== pid) return false;
  const name = optionalString(proc.name);
  if (isShellForegroundName(name)) return false;
  if (knownHcProvider(name) === "codex") return true;
  return (
    Array.isArray(proc.argv) &&
    proc.argv.includes("--remote") &&
    proc.argv.some((arg) => typeof arg === "string" && arg.toLowerCase().includes("codex"))
  );
}
async function terminateTerminal(
  record: SessionRecord,
  binary: string,
  owner?: OwnerIdentity,
): Promise<void> {
  const pane = record.pane_id;
  if (!pane || detectTerminalBackend(binary) === "none" || isDirectCodexHandle(pane)) return;
  let info: ObjectValue;
  try {
    info = object((await api(binary, "pane.process_info", { pane_id: pane })).process_info);
  } catch (error) {
    if (error instanceof Error && error.message.includes("not_found")) return;
    throw error;
  }
  check(info.foreground_known !== false, "terminal foreground is not confirmed");
  const front = array(info.foreground_processes).map(object);
  const pid = Number(info.foreground_process_group_id);
  const directCodexTerminal =
    record.provider === "codex" &&
    pid === info.shell_pid &&
    front.some((p) => isCodexForegroundProcess(p, pid));
  if (pid === info.shell_pid && !directCodexTerminal) return;
  const agents = array((await api(binary, "agent.list", {})).agents).map(object);
  check(
    agents.some(
      (a) =>
        a.pane_id === pane &&
        (sameReference(a, record) ||
          (!record.reference &&
            a.terminal_id === record.terminal_id &&
            (a.agent === record.provider || a.launch_pending))),
    ),
    "terminal session identity changed",
  );
  const ticks = startTicks(pid);
  check(
    pid > 1 &&
      (pid !== info.shell_pid || directCodexTerminal) &&
      ticks &&
      pgid(pid) === pid &&
      front.some((p) => p.pid === pid),
    "terminal process identity changed",
  );
  const args = processArgv(pid);
  if (record.provider === "codex")
    check(
      front.some((p) => isCodexForegroundProcess(p, pid)) &&
        args.includes("--remote") &&
        owner?.socket &&
        args.includes(`unix://${owner.socket}`),
      "terminal backend is not owned by this session",
    );
  // A managed terminal shares the owner's scope, which also includes local tool descendants.
  if (
    process.platform === "linux" &&
    owner?.budget_unit &&
    readFileSync(`/proc/${pid}/cgroup`, "utf8").trim().endsWith(`/${owner.budget_unit}`)
  )
    return;
  if (process.platform === "darwin" && record.provider === "claude") {
    check(
      args.some((a) => a.toLowerCase().includes("claude")),
      "terminal provider identity changed",
    );
    await stopProcessGroup({ pane, pid, start_ticks: ticks });
    return;
  }
  check(record.provider === "codex" && owner, "terminal has no managed resource owner");
  await stopProcessGroup({ pane, pid, start_ticks: ticks });
}
export function sessionTerminators(binary: string): Record<Provider, SessionTerminator> {
  const terminal: SessionTerminator = {
    ownerLock: (record) => ownerLock(string(record.pane_id)),
    isDetached: detachedCodex,
    sharesOwner: (record, other) => {
      if (!record.pane_id || !other.pane_id || other.provider !== "codex") return false;
      const a = savedOwner(record.pane_id),
        b = savedOwner(other.pane_id);
      return Boolean(a && b && a.pid === b.pid && a.start_ticks === b.start_ticks);
    },
    terminate: async (record, peers) => {
      const pane = string(record.pane_id),
        saved = record.provider === "codex" ? savedOwner(pane) : undefined;
      let owner: OwnerIdentity | undefined;
      let reference: Reference | undefined;
      if (saved && live(saved.pid, saved.start_ticks)) {
        owner = readRegistry(pane);
        const loaded = array(
          object(await backendRpc(pane, "thread/loaded/list", {}, 2000)).data,
        ).map(string);
        const ownedByRecord = await verifyOwnedCodexThreads(
          pane,
          record.reference?.value,
          loaded,
          peers,
        );
        check(ownedByRecord, "session backend is shared or its thread changed");
        if (!record.reference && loaded.length === 1)
          reference = {
            source: "kite:codex",
            agent: "codex",
            kind: "id",
            value: string(loaded[0]),
          };
        check(
          !reference || !peers.some((r) => same(r.reference, reference)),
          "session thread is shared",
        );
      } else if (saved?.socket)
        check(!(await listening(saved.socket)), "session backend identity changed");
      if (record.provider === "claude" && process.platform === "linux") {
        // Claude's managed scope is rooted in its verified pane shell, not an app-server.
        let info: ObjectValue;
        try {
          info = object((await api(binary, "pane.process_info", { pane_id: pane })).process_info);
        } catch (error) {
          if (error instanceof Error && error.message.includes("not_found")) return;
          throw error;
        }
        const pid = Number(info.shell_pid),
          ticks = startTicks(pid);
        check(ticks, "terminal shell identity unavailable");
        const unit = scopeName(pane, pid, ticks);
        if (
          readFileSync(`/proc/${pid}/cgroup`, "utf8").trim().endsWith(`/kite-agents.slice/${unit}`)
        ) {
          owner = { pane, pid, start_ticks: ticks, budget_unit: unit };
        }
      }
      await terminateTerminal(record, binary, owner);
      if (!owner) return;
      if (record.provider === "codex") {
        check(pgid(owner.pid) === owner.pid, "backend process group changed");
        if (owner.budget_unit) await stopOwner(owner);
        else await stopProcessGroup(owner);
      } else {
        await reclaimCache(string(owner.budget_unit));
        await killScope(string(owner.budget_unit));
      }
      await waitStopped(owner);
      if (record.provider === "codex" && same(readJson(registryPath(pane)), owner)) {
        unlinkSync(registryPath(pane));
        cleanupStaleSocket(owner.socket);
      }
      return reference;
    },
  };
  const managed: SessionTerminator = {
    ownerLock: (record) => join(harnessDirectory(string(record.reference?.value)), "owner.lock"),
    sharesOwner: (record, other) =>
      Boolean(record.reference && same(record.reference, other.reference)),
    terminate: async (record): Promise<Reference | undefined> => {
      const ref = record.reference;
      check(
        ref?.source === "kite:harness" && ref.agent === record.provider && ref.kind === "id",
        "unmanaged harness reference",
      );
      const path = harnessDirectory(ref.value),
        info = harnessInfo(readJson(join(path, "session.json")));
      check(
        info.id === record.id && info.thread === ref.value && info.provider === record.provider,
        "harness session identity changed",
      );
      const stateFile = readStateFile(path);
      if (!stateFile.exists) {
        check(!(await socketListening(join(path, "owner.sock"))), "harness identity unavailable");
        check(!hasLiveHarnessProcess(ref.value), "harness identity unavailable");
        return;
      }
      const state = stateFile.valid ? stateFile.value : undefined;
      const pid = state && typeof state.pid === "number" ? state.pid : undefined;
      const ticks = state && typeof state.start_ticks === "string" ? state.start_ticks : undefined;
      if (!state || pid === undefined || ticks === undefined) {
        check(!(await socketListening(join(path, "owner.sock"))), "harness owner identity changed");
        check(!hasLiveHarnessProcess(ref.value), "harness owner identity changed");
        return;
      }
      if (!isRecordedOwnerLive(state, ref.value)) {
        check(!(await socketListening(join(path, "owner.sock"))), "harness owner identity changed");
        return;
      }
      check(
        Number.isSafeInteger(pid) && pid > 1 && ticks.length > 0 && live(pid, ticks),
        "harness owner identity changed",
      );
      const args = processArgv(pid),
        unit = scopeName(string(record.pane_id), pid, ticks);
      check(
        args.includes("harness-owner") &&
          args.includes(ref.value) &&
          (process.platform === "darwin"
            ? pgid(pid) === pid
            : readFileSync(`/proc/${pid}/cgroup`, "utf8")
                .trim()
                .endsWith(`/kite-agents.slice/${unit}`)),
        "harness is outside its managed scope",
      );
      if (process.platform === "darwin")
        await stopProcessGroup({ pane: string(record.pane_id), pid, start_ticks: ticks });
      else {
        await reclaimCache(unit);
        await killScope(unit);
      }
      await waitStopped({ pane: string(record.pane_id), pid, start_ticks: ticks });
      return undefined;
    },
  };
  return {
    codex: terminal,
    claude: terminal,
    dsh: managed,
    ply: managed,
    antigravity: managed,
    pi: managed,
  };
}
export async function sessionDelete(
  id: string,
  binary: string,
  adapters: Partial<Record<Provider, SessionTerminator>> = sessionTerminators(binary),
): Promise<Catalog> {
  return locked(sessionLock(id), async () => {
    const saved = await sessionForUpdate(id);
    if (!saved) return catalogRead();
    const record = deletionTarget(saved);
    const adapter = adapters[record.provider];
    const remove = () =>
      locked(join(catalogRoot(), "sessions.lock"), async () => {
        const catalog = catalogUnlocked(),
          current = catalog.sessions.find((r) => r.id === id),
          peers = catalog.sessions.filter((r) => r.id !== id);
        check(same(saved, current), "session changed during deletion");
        check(
          !peers.some((r) => record.reference && same(record.reference, r.reference)),
          "session owner is shared",
        );
        const shared = peers.filter(
            (r) =>
              (record.pane_id && r.pane_id === record.pane_id) || adapter?.sharesOwner(record, r),
          ),
          detached = shared.length > 0 && (await adapter?.isDetached?.(record, shared));
        check(!shared.length || detached, "session owner is shared");
        if (record.pane_id && !detached) {
          check(adapter, "session termination is unavailable");
          const reference = await adapter.terminate(record, peers);
          if (reference) markSessionDeleted({ ...record, reference });
        }
        markSessionDeleted(record);
        discardTurnProjection(record);
        return saveCatalogUnlocked({
          ...catalog,
          sessions: catalog.sessions.filter((r) => r.id !== id),
        });
      });
    return record.pane_id && adapter ? locked(adapter.ownerLock(record), remove) : remove();
  });
}

function deletionTarget(record: SessionRecord): SessionRecord {
  if (!isManagedProvider(record.provider) || record.pane_id || record.reference) return record;
  // Startup may have launched an owner before it could attach its identity to the catalog.
  const thread = newHarnessThread(record.id);
  if (!existsSync(join(harnessDirectory(thread), "session.json"))) return record;
  return {
    ...record,
    pane_id: `kite-harness-${thread}`,
    reference: { source: "kite:harness", agent: record.provider, kind: "id", value: thread },
  };
}
