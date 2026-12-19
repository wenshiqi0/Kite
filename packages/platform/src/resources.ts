/** Linux mechanisms only. Rust remains responsible for memory admission and thresholds. */
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { writeFile } from "node:fs/promises";
import { cpus, loadavg } from "node:os";
import { basename, dirname, isAbsolute, join } from "node:path";
import { check, integer, type Json, object, type SessionRecord, string } from "@kite/protocol";
import {
  atomic,
  exec,
  home,
  locked,
  privateDir,
  readJson,
  run,
  same,
  selfCommand,
  sleep,
  startTicks,
  tryLock,
} from "@kite/runtime";
import { darwinProcess, darwinProcessIds } from "@kite/runtime/darwin";
export const SLICE = "kite-agents.slice",
  MIN_CGROUP = 16 * 1024 * 1024,
  SCOPE_UNIT_RE = /^kite-agent-\d+-\d+\.scope$/;
const SD_MESSAGE_UNIT_OUT_OF_MEMORY = "fe6faa94e7774663a0da52717891d8ef",
  OOM_JOURNAL_TIMEOUT_MS = 2000,
  OOM_JOURNAL_LINES = 30,
  OOM_JOURNAL_BYTES = 256 * 1024;
export interface ProcessFact {
  pid: number;
  ppid: number;
  started: string;
  uid: number;
  name: string;
  ticks: number;
  rss: number;
  reserved: number;
  cgroup: string;
}
export interface OwnerIdentity {
  pane: string;
  pid: number;
  start_ticks: string;
  socket?: string;
  budget_unit?: string;
  bootstrap_pid?: number;
  shell_pid?: number;
  registry_managed?: boolean;
  delegate_scope?: boolean;
  [key: string]: unknown;
}
interface Reservation {
  pid: number;
  started: string;
  reserved: number;
}
interface ScopeOwner {
  pane: string;
  pid: number;
  started: string;
  created_ms: number;
}
interface Ledger {
  version: 1;
  legacy: Record<string, Reservation>;
  units: Record<string, ScopeOwner>;
  limit_bytes?: number;
  high_bytes?: number;
}
export interface ResourceHooks {
  catalog(): Promise<SessionRecord[]>;
  managed(
    binary: string,
    table: Map<number, ProcessFact>,
  ): Promise<[OwnerIdentity, ProcessFact[]][]>;
  readRegistry(pane: string): OwnerIdentity;
  registryPath(pane: string): string;
  ownerLock(pane: string): string;
  sessionLock(id: string): string;
}
let hooks: ResourceHooks | undefined;
export const setResourceHooks = (value: ResourceHooks): void => {
  hooks = value;
};
function host(): ResourceHooks {
  check(hooks, "provider resource hooks unavailable");
  return hooks;
}
export const resourceRoot = () => privateDir(join(home(), ".local/state/kite/resources"));
export const scopeName = (_pane: string, pid: number, started: string) => {
  check(
    Number.isSafeInteger(pid) && pid > 1 && /^\d+$/.test(started),
    "invalid resource scope identity",
  );
  return `kite-agent-${pid}-${started}.scope`;
};
export const insideBudget = (p: ProcessFact) => p.cgroup.includes(`/${SLICE}/`);
export function proc(pid: number): ProcessFact {
  if (process.platform === "darwin") {
    const fact = darwinProcess(pid);
    check(fact && fact.status !== 5, "process is unavailable");
    // Only identity/ancestry are used for Mac lifecycle control. Resource
    // sampling is not advertised on Mac; Linux accounting fields stay unset.
    return {
      pid,
      ppid: fact.ppid,
      started: fact.started,
      uid: fact.uid,
      name: fact.name,
      ticks: 0,
      rss: 0,
      reserved: 0,
      cgroup: "",
    };
  }
  const root = `/proc/${pid}`,
    stat = readFileSync(`${root}/stat`, "utf8").split(") ").at(-1)?.trim().split(/\s+/);
  check(stat && stat.length > 19, "invalid process stat");
  const status = Object.fromEntries(
    readFileSync(`${root}/status`, "utf8")
      .trim()
      .split("\n")
      .map((line) => {
        const at = line.indexOf(":");
        return [line.slice(0, at), line.slice(at + 1).trim()];
      }),
  );
  const memory = (key: string) => Number((status[key] || "0").split(/\s+/)[0]) * 1024;
  return {
    pid,
    ppid: Number(stat[1]),
    started: string(stat[19]),
    uid: Number(status.Uid?.split(/\s+/)[0]),
    name: (status.Name || "").slice(0, 64),
    ticks: Number(stat[11]) + Number(stat[12]),
    rss: memory("VmRSS"),
    reserved: memory("VmRSS") + memory("VmSwap") + memory("VmPTE") + 262144,
    cgroup: readFileSync(`${root}/cgroup`, "utf8").trim().replace(/^0::/, ""),
  };
}
export function processes(): Map<number, ProcessFact> {
  const table = new Map<number, ProcessFact>();
  const entries =
    process.platform === "darwin" ? darwinProcessIds().map(String) : readdirSync("/proc");
  for (const file of entries) {
    if (!/^\d+$/.test(file)) continue;
    try {
      const p = proc(Number(file));
      table.set(p.pid, p);
    } catch {
      /* processes may exit while sampled */
    }
  }
  return table;
}
export function descendants(table: Map<number, ProcessFact>, roots: number[]): ProcessFact[] {
  const found = new Set(roots);
  let changed = true;
  while (changed) {
    changed = false;
    for (const [pid, p] of table)
      if (found.has(p.ppid) && !found.has(pid)) {
        found.add(pid);
        changed = true;
      }
  }
  return [...found].flatMap((pid) => {
    const p = table.get(pid);
    return p ? [p] : [];
  });
}
export function processTree(roots: number[]): ProcessFact[] {
  if (process.platform === "darwin") return descendants(processes(), roots);
  const visited = new Map<number, ProcessFact>();
  const queue: number[] = [];
  for (const pid of roots) {
    if (!Number.isSafeInteger(pid) || pid <= 1 || visited.has(pid)) continue;
    try {
      const fact = proc(pid);
      visited.set(pid, fact);
      queue.push(pid);
    } catch {
      /* process may have exited */
    }
  }
  while (queue.length > 0) {
    const pid = queue.shift();
    if (pid === undefined) break;
    let tasks: string[];
    try {
      tasks = readdirSync(`/proc/${pid}/task`);
    } catch {
      return descendants(processes(), roots);
    }
    for (const tid of tasks) {
      let raw: string;
      try {
        raw = readFileSync(`/proc/${pid}/task/${tid}/children`, "utf8").trim();
      } catch (error) {
        const code = (error as NodeJS.ErrnoException).code;
        if (code === "ENOENT") continue;
        return descendants(processes(), roots);
      }
      if (!raw) continue;
      for (const token of raw.split(/\s+/)) {
        const child = Number(token);
        if (!Number.isSafeInteger(child) || child <= 1 || visited.has(child)) continue;
        try {
          const fact = proc(child);
          visited.set(child, fact);
          queue.push(child);
        } catch {
          /* child may have exited while sampled */
        }
      }
    }
  }
  return [...visited.values()];
}
export function liveLegacyTargeted(
  value: Ledger,
  readProc: (pid: number) => Pick<ProcessFact, "started"> = proc,
): Record<string, Reservation> {
  const result: Record<string, Reservation> = {};
  for (const [key, r] of Object.entries(value.legacy)) {
    try {
      if (readProc(r.pid).started === r.started) result[key] = r;
    } catch {
      /* legacy process exited */
    }
  }
  return result;
}
/** True only when cgroupfs already exists and enforces exact configured slice limits. */
export function sliceMatchesConfig(sliceDir: string, maximum: number, highLimit: number): boolean {
  if (!sliceDir || sliceDir.split("/").includes("..") || !existsSync(sliceDir)) return false;
  if (!Number.isSafeInteger(maximum) || maximum <= 0) return false;
  if (!Number.isSafeInteger(highLimit) || highLimit <= 0) return false;
  return (
    readTrimmed(join(sliceDir, "memory.max")) === String(maximum) &&
    readTrimmed(join(sliceDir, "memory.high")) === String(highLimit) &&
    readTrimmed(join(sliceDir, "memory.swap.max")) === "0" &&
    readTrimmed(join(sliceDir, "memory.current")) !== null
  );
}
export function ledger(): Ledger {
  const path = join(resourceRoot(), "budget.json");
  if (!existsSync(path)) return { version: 1, legacy: {}, units: {} };
  const raw = object(readJson(path));
  check(raw.version === 1, "invalid resource ledger; original file preserved");
  const legacy = object(raw.legacy),
    units = object(raw.units);
  check(
    Object.keys(legacy).length <= 4096 && Object.keys(units).length <= 1024,
    "resource ledger capacity exceeded",
  );
  const result: Ledger = { version: 1, legacy: {}, units: {} };
  for (const [key, value] of Object.entries(legacy)) {
    const row = object(value),
      pid = integer(row.pid),
      started = string(row.started),
      reserved = integer(row.reserved);
    check(
      pid > 1 && /^\d+$/.test(started) && reserved >= 0 && key === `${pid}:${started}`,
      "invalid legacy memory reservation",
    );
    result.legacy[key] = { pid, started, reserved };
  }
  for (const [unit, value] of Object.entries(units)) {
    const row = object(value),
      pane = string(row.pane),
      pid = integer(row.pid),
      started = string(row.started);
    check(unit === scopeName(pane, pid, started), "invalid resource scope identity");
    result.units[unit] = { pane, pid, started, created_ms: integer(row.created_ms) };
  }
  if (raw.limit_bytes !== undefined) result.limit_bytes = integer(raw.limit_bytes);
  if (raw.high_bytes !== undefined) result.high_bytes = integer(raw.high_bytes);
  return result;
}
export function liveLegacy(
  value: Ledger,
  table: Map<number, ProcessFact>,
): Record<string, Reservation> {
  return Object.fromEntries(
    Object.entries(value.legacy).filter(([, r]) => table.get(r.pid)?.started === r.started),
  );
}
async function command(args: string[]): Promise<string> {
  return (await run(args, { timeout: 8000 })).stdout.toString().trim();
}
export function busArgs(method: string, signature: string, ...args: (string | number)[]): string[] {
  return [
    "busctl",
    "--user",
    "--timeout=5",
    "call",
    "org.freedesktop.systemd1",
    "/org/freedesktop/systemd1",
    "org.freedesktop.systemd1.Manager",
    method,
    signature,
    ...args.map(String),
  ];
}
const bus = (method: string, signature: string, ...args: (string | number)[]) =>
  command(busArgs(method, signature, ...args));
export function startTransientScopeArgs(
  unit: string,
  pids: number[],
  options: { core: boolean; slice?: string | undefined; oomPolicy?: "continue" | undefined },
): (string | number)[] {
  const properties: (string | number)[][] = [];
  if (options.core) {
    // Reattaching a Core terminal to a running owner can introduce a
    // second shell. systemd requires delegation at scope creation time
    // to attach it later. The hard ceiling stays on the parent slice.
    properties.push(["Delegate", "b", "true"]);
  }
  properties.push(
    ["Description", "s", "Kite managed agent"],
    ["Slice", "s", options.slice ?? SLICE],
    ["CollectMode", "s", "inactive-or-failed"],
  );
  if (options.oomPolicy) {
    // Keep memory.oom.group=0 and prevent systemd from tearing down the whole
    // agent scope when a heavy child tool process is OOM-killed.
    properties.push(["OOMPolicy", "s", options.oomPolicy]);
  }
  properties.push(["PIDs", "au", pids.length, ...pids]);
  return [unit, "fail", properties.length, ...properties.flat(), 0];
}
export function isUnsupportedOomPolicyError(stderr: string): boolean {
  return (
    /\bOOMPolicy\b/.test(stderr) &&
    /(cannot set property|unknown property|propertyreadonly|not supported)/i.test(stderr)
  );
}
export type BusRunner = (args: string[]) => Promise<{ code: number; stderr: Buffer }>;
export async function startTransientScope(
  unit: string,
  pids: number[],
  core: boolean,
  slice = SLICE,
  execBus: BusRunner = (args) => run(args, { timeout: 8000, allowFailure: true }),
): Promise<void> {
  const invoke = (oomPolicy?: "continue") =>
    execBus(
      busArgs(
        "StartTransientUnit",
        "ssa(sv)a(sa(sv))",
        ...startTransientScopeArgs(unit, pids, { core, slice, oomPolicy }),
      ),
    );
  const first = await invoke("continue");
  if (first.code === 0) return;
  const stderr = first.stderr.toString().trim();
  if (isUnsupportedOomPolicyError(stderr)) {
    // Scope OOMPolicy= was added in systemd 253; retry without it on older
    // Linux hosts rather than failing agent startup.
    const retry = await invoke(undefined);
    if (retry.code === 0) return;
    const retryError = retry.stderr.toString().trim();
    throw new Error(
      retryError
        ? `systemd StartTransientUnit failed for ${unit}: ${retryError.slice(0, 200)}`
        : `systemd StartTransientUnit failed for ${unit}`,
    );
  }
  throw new Error(
    stderr
      ? `systemd StartTransientUnit failed for ${unit}: ${stderr.slice(0, 200)}`
      : `systemd StartTransientUnit failed for ${unit}`,
  );
}
async function group(unit: string): Promise<string | undefined> {
  const result = await run(
    ["systemctl", "--user", "show", unit, "-p", "ControlGroup", "-p", "LoadState"],
    { allowFailure: true },
  );
  const fields = Object.fromEntries(
    result.stdout
      .toString()
      .trim()
      .split("\n")
      .filter((s) => s.includes("="))
      .map((s) => {
        const i = s.indexOf("=");
        return [s.slice(0, i), s.slice(i + 1)];
      }),
  );
  if (fields.LoadState === "not-found") return undefined;
  check(result.code === 0, "resource unit inspection failed");
  const value = fields.ControlGroup;
  if (!value) return undefined;
  const path = join("/sys/fs/cgroup", value);
  check(!value.split("/").includes("..") && existsSync(path), "invalid control group");
  return path;
}
export async function attachScope(
  unit: string,
  items: ProcessFact[],
  core: boolean,
  slice = SLICE,
): Promise<void> {
  const pids = items.flatMap((p) => {
    try {
      const fresh = proc(p.pid);
      return fresh.uid === process.getuid?.() && fresh.started === p.started ? [p.pid] : [];
    } catch {
      return [];
    }
  });
  if (!pids.length) return;
  const attachExisting = async (existing: string) => {
    check(
      existing.includes(`/${slice}/`) && existing.endsWith(`/${unit}`),
      "resource scope identity mismatch",
    );
    try {
      await bus("AttachProcessesToUnit", "ssau", unit, "", pids.length, ...pids);
    } catch {
      throw new Error(`systemd AttachProcessesToUnit failed for ${unit}`);
    }
  };
  const manager = deriveUserManagerCgroupSync(readCgroupV2Path());
  const sliceDir =
    manager && manager !== "/" && !manager.split("/").includes("..")
      ? join("/sys/fs/cgroup", manager, "kite.slice", slice)
      : undefined;
  if (sliceDir && existsSync(sliceDir)) {
    const unitDir = join(sliceDir, unit);
    if (existsSync(unitDir)) {
      await attachExisting(unitDir);
    } else {
      try {
        await startTransientScope(unit, pids, core, slice);
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        if (/UnitExists|already exists/i.test(message)) {
          const existing = await group(unit);
          check(existing, `systemd StartTransientUnit failed for ${unit}: ${message}`);
          await attachExisting(existing);
        } else {
          throw error;
        }
      }
    }
  } else {
    const existing = await group(unit);
    if (existing) {
      await attachExisting(existing);
    } else {
      await startTransientScope(unit, pids, core, slice);
    }
  }
  const deadline = Date.now() + 3000;
  while (Date.now() < deadline) {
    const pending = pids.filter((pid) => {
      try {
        return !proc(pid).cgroup.endsWith(`/${unit}`);
      } catch {
        return false;
      }
    });
    if (!pending.length) return;
    await sleep(20);
  }
  throw new Error("resource scope adoption was not confirmed");
}
export interface SliceBudgetDeps {
  cgroupRoot?: string;
  resolveSliceDir?: () => Promise<string | undefined>;
  prepareLimit?: (path: string, maximum: number) => Promise<void>;
  applySliceProperties?: (maximum: number, highLimit: number) => Promise<void>;
  setSlicePropertiesFast?: (maximum: number, highLimit: number) => Promise<void>;
  applySlicePropertiesFallback?: (maximum: number, highLimit: number) => Promise<void>;
}
export interface AttachCoreTerminalOptions extends SliceBudgetDeps {
  platform?: NodeJS.Platform;
  uid?: number;
  readProc?: (pid: number) => ProcessFact;
  readTree?: (roots: number[]) => ProcessFact[];
  resolveManager?: () => Promise<string>;
  attach?: (unit: string, items: ProcessFact[], core: boolean) => Promise<void>;
}
export async function resolveUserManagerCgroup(
  options: {
    cgroupRoot?: string;
    procSelfCgroup?: string;
    runSystemctl?: () => Promise<string>;
  } = {},
): Promise<string> {
  const cgroupRoot = options.cgroupRoot ?? "/sys/fs/cgroup";
  const derivedManager = deriveUserManagerCgroupSync(readCgroupV2Path(options.procSelfCgroup));
  const manager =
    derivedManager &&
    derivedManager !== "/" &&
    !derivedManager.split("/").includes("..") &&
    existsSync(join(cgroupRoot, derivedManager))
      ? derivedManager
      : options.runSystemctl
        ? await options.runSystemctl()
        : await command(["systemctl", "--user", "show", "-p", "ControlGroup", "--value"]);
  check(manager && manager !== "/", "user resource delegation unavailable");
  return manager;
}
async function applySliceBudget(
  value: Ledger,
  manager: string,
  limit: number,
  high: number,
  deps: SliceBudgetDeps = {},
): Promise<{ reserved: number; maximum: number; highLimit: number }> {
  check(
    Number.isSafeInteger(limit) && limit >= MIN_CGROUP && Number.isSafeInteger(high) && high > 0,
    "invalid memory budget",
  );
  const reserved = Object.values(value.legacy).reduce((n, p) => n + p.reserved, 0),
    maximum = limit - reserved;
  check(maximum >= MIN_CGROUP, "agent memory budget is below existing allocations");
  const highLimit = Math.max(MIN_CGROUP, Math.min(maximum, high - reserved));
  const cgroupRoot = deps.cgroupRoot ?? "/sys/fs/cgroup";
  const sliceDir = join(cgroupRoot, manager, "kite.slice", SLICE);
  value.limit_bytes = limit;
  value.high_bytes = high;
  if (!sliceMatchesConfig(sliceDir, maximum, highLimit)) {
    const warmSliceDir = !deps.resolveSliceDir && existsSync(sliceDir) ? sliceDir : undefined;
    const existing = deps.resolveSliceDir
      ? await deps.resolveSliceDir()
      : (warmSliceDir ?? (await group(SLICE)));
    if (existing) {
      if (deps.prepareLimit) await deps.prepareLimit(existing, maximum);
      else await prepareMemoryLimit(existing, maximum);
    }
    atomic(join(resourceRoot(), "budget.json"), value);
    let fastApplied = false;
    if (deps.applySliceProperties) {
      await deps.applySliceProperties(maximum, highLimit);
    } else {
      if (existing && (warmSliceDir || deps.setSlicePropertiesFast)) {
        try {
          if (deps.setSlicePropertiesFast) {
            await deps.setSlicePropertiesFast(maximum, highLimit);
          } else {
            await bus(
              "SetUnitProperties",
              "sba(sv)",
              SLICE,
              "true",
              4,
              "MemoryAccounting",
              "b",
              "true",
              "MemoryMax",
              "t",
              maximum,
              "MemoryHigh",
              "t",
              highLimit,
              "MemorySwapMax",
              "t",
              0,
            );
          }
          fastApplied = sliceMatchesConfig(existing, maximum, highLimit);
        } catch {
          fastApplied = false;
        }
      }
      if (!fastApplied) {
        if (deps.applySlicePropertiesFallback) {
          await deps.applySlicePropertiesFallback(maximum, highLimit);
        } else {
          await command([
            "systemctl",
            "--user",
            "set-property",
            "--runtime",
            SLICE,
            "MemoryAccounting=yes",
            `MemoryMax=${maximum}`,
            `MemoryHigh=${highLimit}`,
            "MemorySwapMax=0",
          ]);
          await command(["systemctl", "--user", "start", SLICE]);
        }
      }
    }
    if (!fastApplied) {
      const path = deps.resolveSliceDir
        ? await deps.resolveSliceDir()
        : existsSync(sliceDir)
          ? sliceDir
          : await group(SLICE);
      check(
        path && readFileSync(join(path, "memory.max"), "utf8").trim() === String(maximum),
        "kernel memory limit was not applied",
      );
    }
  }
  return { reserved, maximum, highLimit };
}
export async function attachCoreTerminal(
  unit: string,
  pane: string,
  ownerPid: number,
  ownerStarted: string,
  terminalPid: number,
  options: AttachCoreTerminalOptions = {},
): Promise<void> {
  if ((options.platform ?? process.platform) !== "linux") return;
  check(SCOPE_UNIT_RE.test(unit), "invalid resource scope identity");
  const expectedUid = options.uid ?? process.getuid?.();
  const readProc = options.readProc ?? proc;
  const readTree = options.readTree ?? processTree;
  await locked(join(resourceRoot(), "budget.lock"), async () => {
    const owner = readProc(ownerPid);
    check(
      owner.uid === expectedUid &&
        owner.started === ownerStarted &&
        owner.cgroup.endsWith(`/${unit}`),
      "resource owner identity changed",
    );
    const items = readTree([terminalPid]);
    check(
      items.some((p) => p.pid === terminalPid),
      "terminal process unavailable for scope adoption",
    );
    const value = ledger();
    value.legacy = options.readProc
      ? Object.fromEntries(
          Object.entries(value.legacy).filter(([, r]) => {
            try {
              const p = readProc(r.pid);
              return p.started === r.started && p.uid === expectedUid;
            } catch {
              return false;
            }
          }),
        )
      : liveLegacyTargeted(value);
    // Always read the authoritative budget under `budget.lock` so a stale pre-lock
    // admission snapshot can never overwrite a concurrent budget reduction.
    const limit = value.limit_bytes;
    const high = value.high_bytes;
    check(
      typeof limit === "number" &&
        Number.isSafeInteger(limit) &&
        limit >= MIN_CGROUP &&
        typeof high === "number" &&
        Number.isSafeInteger(high) &&
        high > 0,
      "invalid memory budget",
    );
    const manager = options.resolveManager
      ? await options.resolveManager()
      : await resolveUserManagerCgroup(
          options.cgroupRoot ? { cgroupRoot: options.cgroupRoot } : {},
        );
    check(manager && manager !== "/", "user resource delegation unavailable");
    for (const p of items) {
      check(
        p.uid === expectedUid && p.cgroup.startsWith(`${manager}/`),
        "process is outside the managed user hierarchy",
      );
      if (!insideBudget(p)) {
        value.legacy[`${p.pid}:${p.started}`] ??= {
          pid: p.pid,
          started: p.started,
          reserved: p.reserved,
        };
      }
    }
    await applySliceBudget(value, manager, limit, high, options);
    const toAttach = items.filter((p) => !p.cgroup.endsWith(`/${unit}`));
    if (options.attach) await options.attach(unit, toAttach, true);
    else await attachScope(unit, toAttach, true);
    value.units[unit] = {
      pane,
      pid: ownerPid,
      started: ownerStarted,
      created_ms: value.units[unit]?.created_ms ?? Date.now(),
    };
    atomic(join(resourceRoot(), "budget.json"), value);
  });
}
export async function cleanupFailedScope(unit: string): Promise<void> {
  if (process.platform !== "linux" || !SCOPE_UNIT_RE.test(unit)) return;
  try {
    await killScope(unit);
  } catch {
    /* scope may not have been created or may already be empty */
  }
  try {
    await locked(join(resourceRoot(), "budget.lock"), () => {
      const value = ledger();
      if (unit in value.units) {
        delete value.units[unit];
        atomic(join(resourceRoot(), "budget.json"), value);
      }
    });
  } catch {
    /* best-effort ledger cleanup */
  }
}
/**
 * Under `budget.lock`, launch-admission callers prefer the locked ledger's
 * authoritative budget over a stale pre-lock `resource-admit` snapshot so a
 * concurrent budget reduction (`resources configure`) is never reverted.
 */
export function authoritativeBudget(
  value: Pick<Ledger, "limit_bytes" | "high_bytes">,
  admittedLimit: number,
  admittedHigh: number,
): { limit: number; high: number } {
  if (
    typeof value.limit_bytes === "number" &&
    Number.isSafeInteger(value.limit_bytes) &&
    value.limit_bytes >= MIN_CGROUP &&
    typeof value.high_bytes === "number" &&
    Number.isSafeInteger(value.high_bytes) &&
    value.high_bytes > 0
  ) {
    return { limit: value.limit_bytes, high: value.high_bytes };
  }
  return { limit: admittedLimit, high: admittedHigh };
}
export interface ConfigureOptions extends SliceBudgetDeps {
  preferLockedBudget?: boolean;
  uid?: number;
  readProc?: (pid: number) => Pick<ProcessFact, "started">;
  resolveManager?: () => Promise<string>;
  attach?: (unit: string, items: ProcessFact[], core: boolean) => Promise<void>;
}
export async function configure(
  limit: number,
  high: number,
  binary: string,
  adopt = true,
  extra?: [OwnerIdentity, ProcessFact[]],
  options: ConfigureOptions = {},
): Promise<Json> {
  check(
    Number.isSafeInteger(limit) && limit >= MIN_CGROUP && Number.isSafeInteger(high) && high > 0,
    "invalid memory budget",
  );
  const expectedUid = options.uid ?? process.getuid?.();
  return locked(join(resourceRoot(), "budget.lock"), async () => {
    const value = ledger();
    let owners: [OwnerIdentity, ProcessFact[]][];
    if (adopt) {
      const table = processes();
      value.legacy = liveLegacy(value, table);
      owners = await host().managed(binary, table);
    } else {
      value.legacy = liveLegacyTargeted(value, options.readProc);
      owners = [];
    }
    if (extra) owners.push(extra);
    const manager = options.resolveManager
      ? await options.resolveManager()
      : await resolveUserManagerCgroup(
          options.cgroupRoot ? { cgroupRoot: options.cgroupRoot } : {},
        );
    for (const [owner, items] of owners)
      for (const p of items) {
        check(
          p.uid === expectedUid && p.cgroup.startsWith(`${manager}/`),
          "process is outside the managed user hierarchy",
        );
        if (!insideBudget(p) && p.pid !== owner.bootstrap_pid)
          value.legacy[`${p.pid}:${p.started}`] ??= {
            pid: p.pid,
            started: p.started,
            reserved: p.reserved,
          };
      }
    const effective = options.preferLockedBudget
      ? authoritativeBudget(value, limit, high)
      : { limit, high };
    const { reserved, maximum } = await applySliceBudget(
      value,
      manager,
      effective.limit,
      effective.high,
      options,
    );
    for (const [owner, items] of owners) {
      const unit = scopeName(owner.pane, owner.pid, owner.start_ticks),
        oldGroups = new Set(
          items
            .filter((p) => p.pid === owner.pid || p.pid === owner.shell_pid)
            .map((p) => p.cgroup),
        ),
        stable = [...oldGroups].every((g) => g.endsWith(`/${unit}`));
      const targetItems = owner.bootstrap_pid
        ? items
        : items.filter((p) => !insideBudget(p) || (!stable && oldGroups.has(p.cgroup)));
      const delegate = Boolean(owner.delegate_scope || owner.pane.startsWith("hc:"));
      if (options.attach) await options.attach(unit, targetItems, delegate);
      else await attachScope(unit, targetItems, delegate);
      value.units[unit] = {
        pane: owner.pane,
        pid: owner.pid,
        started: owner.start_ticks,
        created_ms: Date.now(),
      };
      if (!owner.bootstrap_pid && owner.registry_managed !== false) {
        await locked(host().ownerLock(owner.pane), () => {
          const fresh = host().readRegistry(owner.pane);
          check(
            fresh.pid === owner.pid && fresh.start_ticks === owner.start_ticks,
            "agent owner changed during resource adoption",
          );
          if (fresh.budget_unit !== unit)
            atomic(host().registryPath(owner.pane), { ...fresh, budget_unit: unit });
        });
      }
    }
    atomic(join(resourceRoot(), "budget.json"), value);
    return { applied: true, reserved_bytes: reserved, effective_limit_bytes: maximum };
  });
}
export async function reclaimCache(unit: string): Promise<void> {
  if (process.platform === "darwin") return;
  const path = await group(unit);
  if (!path || !SCOPE_UNIT_RE.test(unit) || !path.includes(`/${SLICE}/`)) return;
  try {
    const stats = pairs(join(path, "memory.stat")),
      size = (stats.file || 0) - (stats.shmem || 0);
    if (size > 0) writeFileSync(join(path, "memory.reclaim"), `${size} swappiness=0\n`);
  } catch {
    /* proactive reclaim may be unsupported or memory may remain in use */
  }
}
export async function killScope(unit: string): Promise<void> {
  check(process.platform === "linux", "kernel resource scopes are unavailable on this host");
  const path = await group(unit);
  if (!path) return;
  check(SCOPE_UNIT_RE.test(unit) && path.includes(`/${SLICE}/`), "unmanaged resource scope");
  await bus("KillUnit", "ssi", unit, "all", 15);
  const populated = () => {
    try {
      return Boolean(readFileSync(join(path, "cgroup.procs"), "utf8").trim());
    } catch {
      return false;
    }
  };
  const deadline = Date.now() + 3000;
  while (populated() && Date.now() < deadline) await sleep(50);
  if (populated()) {
    await bus("KillUnit", "ssi", unit, "all", 9);
    const killedDeadline = Date.now() + 2000;
    while (populated() && Date.now() < killedDeadline) await sleep(50);
  }
  check(!populated(), "resource scope is still populated");
}
export async function stopOwner(owner: OwnerIdentity): Promise<void> {
  const current = host().readRegistry(owner.pane),
    unit = scopeName(owner.pane, owner.pid, owner.start_ticks);
  check(
    same(current, owner) &&
      owner.budget_unit === unit &&
      proc(owner.pid).cgroup.endsWith(`/${unit}`),
    "resource owner identity changed",
  );
  await reclaimCache(unit);
  await killScope(unit);
}
export async function reapOrphans(): Promise<void> {
  await locked(join(resourceRoot(), "budget.lock"), async () => {
    const value = ledger(),
      table = processes(),
      records = await host().catalog();
    for (const [unit, owner] of Object.entries(value.units)) {
      if (table.get(owner.pid)?.started === owner.started) continue;
      const leases: (() => void)[] = [];
      try {
        let blocked = false;
        for (const record of records)
          if (record.pane_id === owner.pane) {
            const lease = tryLock(host().sessionLock(record.id));
            if (!lease) {
              blocked = true;
              break;
            }
            leases.push(lease);
          }
        if (blocked) continue;
        let replacement: OwnerIdentity | undefined;
        try {
          replacement = host().readRegistry(owner.pane);
        } catch {
          /* no replacement */
        }
        if (
          replacement &&
          replacement.pid !== owner.pid &&
          (!replacement.budget_unit || replacement.budget_unit === unit)
        )
          continue;
        await killScope(unit);
        delete value.units[unit];
      } finally {
        for (const release of leases) release();
      }
    }
    value.legacy = liveLegacy(value, table);
    atomic(join(resourceRoot(), "budget.json"), value);
  });
}
function readInteger(path: string): number {
  try {
    const n = Number(readFileSync(path, "utf8").trim());
    return Number.isFinite(n) ? n : 0;
  } catch {
    return 0;
  }
}
function pairs(path: string): Record<string, number> {
  try {
    return Object.fromEntries(
      readFileSync(path, "utf8")
        .trim()
        .split("\n")
        .map((s) => {
          const [k, v] = s.split(/\s+/);
          return [k, Number(v)];
        }),
    );
  } catch {
    return {};
  }
}
/** Keep resident mappings, tmpfs and pending writes charged to the budget. */
export function reclaimableMemory(current: number, stats: Record<string, number>): number {
  const file = Math.max(
    0,
    (stats.file || 0) -
      (stats.shmem || 0) -
      (stats.file_mapped || 0) -
      (stats.file_dirty || 0) -
      (stats.file_writeback || 0),
  );
  return Math.min(current, file + (stats.slab_reclaimable || 0));
}
/** Lowering memory.max must reclaim cache first, without risking a shrink-time OOM. */
export async function prepareMemoryLimit(path: string, maximum: number): Promise<void> {
  const previous = readFileSync(join(path, "memory.max"), "utf8").trim();
  // Reasserting or raising an enforced ceiling needs no free space beneath it.
  if (previous !== "max" && maximum >= Number(previous)) return;
  const target = maximum - MIN_CGROUP,
    current = readInteger(join(path, "memory.current"));
  if (current <= target) return;
  const reclaimable = reclaimableMemory(current, pairs(join(path, "memory.stat")));
  check(current - reclaimable <= target, "agent memory budget cannot shrink below resident use");
  try {
    await writeFile(join(path, "memory.reclaim"), `${current - target} swappiness=0\n`);
  } catch {
    // EAGAIN can still reclaim part of the requested amount; verify actual headroom.
  }
  check(
    readInteger(join(path, "memory.current")) <= target,
    "agent cache could not be reclaimed before shrinking memory budget",
  );
}
export async function userManagerCgroup(
  current: string | undefined,
  lookup: () => Promise<string> = () =>
    command(["systemctl", "--user", "show", "-p", "ControlGroup", "--value"]),
): Promise<string> {
  const marker = current?.indexOf("/app.slice/") ?? -1;
  if (current && marker >= 0) return current.slice(0, marker);
  return lookup();
}
export interface ScopeOomBaseline {
  budget_unit: string;
  slice_oom_kills: number | null;
  scope_oom_kills: number | null;
  memory_limit_bytes: number | null;
  sampled_at_ms: number;
}
export interface ScopeProbeOptions {
  cgroupRoot?: string | undefined;
  procSelfCgroup?: string | undefined;
  budgetLedgerPath?: string | undefined;
  nowMs?: number | undefined;
  platform?: NodeJS.Platform | undefined;
}
export interface ScopeOomKillReadOptions {
  cgroupRoot?: string | undefined;
  procSelfCgroup?: string | undefined;
  sliceDir?: string | undefined;
  platform?: NodeJS.Platform | undefined;
}
export interface ParseScopeOomJournalOptions {
  sinceMs?: number | null | undefined;
  baselineScopeOomKills?: number | null | undefined;
}
export interface ScopeOomJournalSummary {
  entryCount: number;
  totalOomEvents: number;
  recentOomEvents: number;
  unitFailedOomKill: boolean;
  memoryPeakBytes: number | null;
  hasTimestamps: boolean;
  oomDetected: boolean;
}
export interface ScopeOomDiagnosisInput {
  budget_unit: string;
  slice_oom_kills?: number | null | undefined;
  scope_oom_kills?: number | null | undefined;
  memory_limit_bytes?: number | null | undefined;
  started_at_ms?: number | null | undefined;
}
export interface ScopeOomDiagnosis {
  oom_detected: boolean;
  source: "scope_journal" | "slice_counter" | "none";
  budget_unit: string;
  oom_events: number;
  unit_failed_oom_kill: boolean;
  memory_peak_bytes: number | null;
  memory_limit_bytes: number | null;
  slice_oom_delta: number | null;
}
export type JournalRunner = (args: string[]) => Promise<{ code: number; stdout: Buffer }>;
export interface DiagnoseScopeOomOptions {
  cgroupRoot?: string | undefined;
  procSelfCgroup?: string | undefined;
  sliceDir?: string | undefined;
  budgetLedgerPath?: string | undefined;
  execJournal?: JournalRunner | undefined;
  lookupManager?: (() => Promise<string>) | undefined;
  platform?: NodeJS.Platform | undefined;
}
function readCgroupV2Path(procPath = "/proc/self/cgroup"): string | null {
  try {
    const raw = readFileSync(procPath, "utf8");
    for (const line of raw.split("\n")) {
      const trimmed = line.trim();
      if (!trimmed.startsWith("0::")) continue;
      const value = trimmed.slice(3).trim();
      if (value.startsWith("/") && !value.split("/").includes("..")) return value;
    }
    return null;
  } catch {
    return null;
  }
}
function deriveUserManagerCgroupSync(selfCgroup: string | null): string | null {
  if (selfCgroup) {
    const service = selfCgroup.match(/^(.*\/user@\d+\.service)(?:\/|$)/);
    if (service?.[1] && !service[1].split("/").includes("..")) return service[1];
    for (const marker of ["/app.slice/", "/kite.slice/"]) {
      const idx = selfCgroup.indexOf(marker);
      if (idx >= 0) return selfCgroup.slice(0, idx) || "/";
    }
  }
  const uid = process.getuid?.();
  return typeof uid === "number" ? `/user.slice/user-${uid}.slice/user@${uid}.service` : null;
}
function readOomKills(dir: string): number | null {
  try {
    const raw = readFileSync(join(dir, "memory.events"), "utf8").trim();
    for (const line of raw.split("\n")) {
      const [key, val] = line.trim().split(/\s+/);
      if (key === "oom_kill") {
        const n = Number(val);
        return Number.isSafeInteger(n) && n >= 0 ? n : null;
      }
    }
    return null;
  } catch {
    return null;
  }
}
function readMemoryLimit(dir: string): number | null {
  try {
    const raw = readFileSync(join(dir, "memory.max"), "utf8").trim();
    if (!raw || raw === "max") return null;
    const n = Number(raw);
    return Number.isSafeInteger(n) && n > 0 ? n : null;
  } catch {
    return null;
  }
}
function readBudgetLedgerLimit(budgetPath?: string): number | null {
  try {
    const file = budgetPath ?? join(home(), ".local/state/kite/resources", "budget.json");
    if (!existsSync(file)) return null;
    const raw = object(readJson(file));
    const n = Number(raw.limit_bytes);
    return Number.isSafeInteger(n) && n > 0 ? n : null;
  } catch {
    return null;
  }
}
function parseHumanBytes(raw: string): number | null {
  const match = raw.trim().match(/^([0-9]+(?:\.[0-9]+)?)\s*([KMGTPE]?)(?:i?B)?$/i);
  if (!match?.[1]) return null;
  const amount = Number(match[1]);
  if (!Number.isFinite(amount) || amount <= 0) return null;
  const unit = (match[2] ?? "").toUpperCase();
  const multipliers: Record<string, number> = {
    "": 1,
    K: 1024,
    M: 1024 ** 2,
    G: 1024 ** 3,
    T: 1024 ** 4,
    P: 1024 ** 5,
    E: 1024 ** 6,
  };
  const multiplier = multipliers[unit];
  if (!multiplier) return null;
  const bytes = Math.round(amount * multiplier);
  return Number.isSafeInteger(bytes) && bytes > 0 ? bytes : null;
}
/** Best-effort synchronous cgroup OOM baseline for the current agent scope. Never throws. */
export function currentScopeOomBaseline(options?: ScopeProbeOptions): ScopeOomBaseline | null {
  try {
    if ((options?.platform ?? process.platform) !== "linux") return null;
    const cgPath = readCgroupV2Path(options?.procSelfCgroup);
    if (!cgPath) return null;
    const unit = basename(cgPath);
    if (!SCOPE_UNIT_RE.test(unit)) return null;
    const cgroupRoot = options?.cgroupRoot ?? "/sys/fs/cgroup";
    const scopeDir = join(cgroupRoot, cgPath);
    const sliceDir = dirname(scopeDir);
    return {
      budget_unit: unit,
      slice_oom_kills: readOomKills(sliceDir),
      scope_oom_kills: readOomKills(scopeDir),
      memory_limit_bytes:
        readMemoryLimit(sliceDir) ?? readBudgetLedgerLimit(options?.budgetLedgerPath),
      sampled_at_ms: options?.nowMs ?? Date.now(),
    };
  } catch {
    return null;
  }
}
/** Read only the target scope's own memory.events oom_kill counter (excludes siblings). Never throws. */
export function readScopeOomKills(
  budgetUnit: string,
  options?: ScopeOomKillReadOptions,
): number | null {
  try {
    if ((options?.platform ?? process.platform) !== "linux") return null;
    if (!SCOPE_UNIT_RE.test(budgetUnit)) return null;
    const cgroupRoot = options?.cgroupRoot ?? "/sys/fs/cgroup";
    let scopeDir: string | null = null;
    if (options?.sliceDir) {
      scopeDir = join(options.sliceDir, budgetUnit);
    } else {
      const selfCg = readCgroupV2Path(options?.procSelfCgroup);
      if (selfCg?.endsWith(`/${budgetUnit}`)) {
        scopeDir = join(cgroupRoot, selfCg);
      } else {
        const manager = deriveUserManagerCgroupSync(selfCg);
        if (manager) scopeDir = join(cgroupRoot, manager, "kite.slice", SLICE, budgetUnit);
      }
    }
    return scopeDir ? readOomKills(scopeDir) : null;
  } catch {
    return null;
  }
}
/** Parse journalctl (-o json or plain text) lines for a single managed scope unit. */
export function parseScopeOomJournal(
  stdout: string,
  options?: ParseScopeOomJournalOptions,
): ScopeOomJournalSummary {
  let entryCount = 0,
    totalOomEvents = 0,
    recentOomEvents = 0,
    unitFailedOomKill = false,
    memoryPeakBytes: number | null = null,
    hasTimestamps = false;
  const sinceMs = options?.sinceMs ?? null;
  const baselineScopeOomKills = options?.baselineScopeOomKills ?? null;
  for (const rawLine of stdout.split("\n")) {
    const line = rawLine.trim();
    if (!line || /^--\s.+\s--$/.test(line)) continue;
    let message = line,
      messageId = "",
      unitResult = "",
      tsMs: number | null = null,
      peakField = Number.NaN;
    if (line.startsWith("{")) {
      try {
        const parsed = JSON.parse(line) as Record<string, unknown>;
        message = typeof parsed.MESSAGE === "string" ? parsed.MESSAGE : "";
        messageId = typeof parsed.MESSAGE_ID === "string" ? parsed.MESSAGE_ID : "";
        unitResult = typeof parsed.UNIT_RESULT === "string" ? parsed.UNIT_RESULT : "";
        const rawTs = parsed.__REALTIME_TIMESTAMP;
        const tsUs =
          typeof rawTs === "string" || typeof rawTs === "number" ? Number(rawTs) : Number.NaN;
        if (Number.isFinite(tsUs) && tsUs > 0) {
          tsMs = Math.floor(tsUs / 1000);
          hasTimestamps = true;
        }
        const rawPeak = parsed.MEMORY_PEAK;
        peakField =
          typeof rawPeak === "string" || typeof rawPeak === "number" ? Number(rawPeak) : Number.NaN;
      } catch {
        /* fall back to plain-text parsing of the raw line */
      }
    }
    entryCount += 1;
    const withinWindow = sinceMs === null || tsMs === null || tsMs >= sinceMs - 50;
    const isOomEvent =
      messageId === SD_MESSAGE_UNIT_OUT_OF_MEMORY || /killed by the OOM killer/i.test(message);
    if (isOomEvent) {
      totalOomEvents += 1;
      if (withinWindow) recentOomEvents += 1;
    }
    const isUnitFailedOom =
      unitResult === "oom-kill" || /Failed with result ['"]oom-kill['"]/i.test(message);
    if (isUnitFailedOom && withinWindow) unitFailedOomKill = true;
    if (Number.isSafeInteger(peakField) && peakField > 0) {
      memoryPeakBytes = peakField;
    } else if (message) {
      const peakMatch = message.match(
        /\b([0-9]+(?:\.[0-9]+)?\s*[KMGTPE]?(?:i?B)?)\s+memory peak\b/i,
      );
      if (peakMatch?.[1]) {
        const parsedBytes = parseHumanBytes(peakMatch[1]);
        if (parsedBytes !== null) memoryPeakBytes = parsedBytes;
      }
    }
  }
  const oomDetected =
    unitFailedOomKill ||
    (hasTimestamps && sinceMs !== null
      ? recentOomEvents > 0
      : baselineScopeOomKills !== null
        ? totalOomEvents > baselineScopeOomKills
        : totalOomEvents > 0);
  return {
    entryCount,
    totalOomEvents,
    recentOomEvents,
    unitFailedOomKill,
    memoryPeakBytes,
    hasTimestamps,
    oomDetected,
  };
}
/** Cold-start OOM diagnosis combining slice memory.events delta and bounded per-scope journald lookup. Never throws. */
export async function diagnoseScopeOom(
  input: ScopeOomDiagnosisInput,
  options?: DiagnoseScopeOomOptions,
): Promise<ScopeOomDiagnosis> {
  const empty = (
    memoryLimitBytes: number | null = input.memory_limit_bytes ?? null,
    sliceDelta: number | null = null,
    memoryPeakBytes: number | null = null,
  ): ScopeOomDiagnosis => ({
    oom_detected: false,
    source: "none",
    budget_unit: input.budget_unit,
    oom_events: 0,
    unit_failed_oom_kill: false,
    memory_peak_bytes: memoryPeakBytes,
    memory_limit_bytes: memoryLimitBytes,
    slice_oom_delta: sliceDelta,
  });
  try {
    if ((options?.platform ?? process.platform) !== "linux") return empty();
    if (!SCOPE_UNIT_RE.test(input.budget_unit)) return empty();
    const cgroupRoot = options?.cgroupRoot ?? "/sys/fs/cgroup";
    let sliceDir: string | null = options?.sliceDir ?? null;
    if (!sliceDir) {
      const selfCg = readCgroupV2Path(options?.procSelfCgroup);
      let manager = deriveUserManagerCgroupSync(selfCg);
      let candidate = manager ? join(cgroupRoot, manager, "kite.slice", SLICE) : null;
      if (!candidate || !existsSync(candidate)) {
        try {
          const lookedUp = options?.lookupManager
            ? await options.lookupManager()
            : await run(["systemctl", "--user", "show", "-p", "ControlGroup", "--value"], {
                timeout: OOM_JOURNAL_TIMEOUT_MS,
                allowFailure: true,
              }).then((r) => (r.code === 0 ? r.stdout.toString("utf8").trim() : ""));
          if (lookedUp.startsWith("/") && !lookedUp.split("/").includes("..")) {
            manager = lookedUp;
            candidate = join(cgroupRoot, manager, "kite.slice", SLICE);
          }
        } catch {
          /* user manager cgroup lookup unavailable */
        }
      }
      sliceDir = candidate;
    }
    const currentSliceOom = sliceDir ? readOomKills(sliceDir) : null;
    const sliceDelta =
      currentSliceOom !== null &&
      input.slice_oom_kills != null &&
      currentSliceOom >= input.slice_oom_kills
        ? currentSliceOom - input.slice_oom_kills
        : null;
    const memoryLimitBytes =
      input.memory_limit_bytes ??
      (sliceDir ? readMemoryLimit(sliceDir) : null) ??
      readBudgetLedgerLimit(options?.budgetLedgerPath);
    const execJournal: JournalRunner =
      options?.execJournal ??
      ((args) =>
        run(args, {
          timeout: OOM_JOURNAL_TIMEOUT_MS,
          limit: OOM_JOURNAL_BYTES,
          allowFailure: true,
        }));
    let journalOk = false,
      journalStdout = "";
    try {
      const res = await execJournal([
        "journalctl",
        "--user",
        "-q",
        "-u",
        input.budget_unit,
        "-n",
        String(OOM_JOURNAL_LINES),
        "--no-pager",
        "-o",
        "json",
      ]);
      journalOk = res.code === 0;
      journalStdout = res.stdout.toString("utf8");
    } catch {
      /* journalctl unavailable, timed out, or exceeded output cap */
    }
    const parsed = journalOk
      ? parseScopeOomJournal(journalStdout, {
          sinceMs: input.started_at_ms,
          baselineScopeOomKills: input.scope_oom_kills,
        })
      : null;
    const journalHasUnitEntries = Boolean(parsed && parsed.entryCount > 0);
    if (
      parsed?.oomDetected &&
      (sliceDelta === null || sliceDelta > 0 || parsed.unitFailedOomKill)
    ) {
      return {
        oom_detected: true,
        source: "scope_journal",
        budget_unit: input.budget_unit,
        oom_events: Math.max(1, parsed.recentOomEvents || parsed.totalOomEvents),
        unit_failed_oom_kill: parsed.unitFailedOomKill,
        memory_peak_bytes: parsed.memoryPeakBytes,
        memory_limit_bytes: memoryLimitBytes,
        slice_oom_delta: sliceDelta,
      };
    }
    if (journalHasUnitEntries) {
      return empty(memoryLimitBytes, sliceDelta, parsed?.memoryPeakBytes ?? null);
    }
    if (sliceDelta !== null && sliceDelta > 0) {
      return {
        oom_detected: true,
        source: "slice_counter",
        budget_unit: input.budget_unit,
        oom_events: sliceDelta,
        unit_failed_oom_kill: false,
        memory_peak_bytes: null,
        memory_limit_bytes: memoryLimitBytes,
        slice_oom_delta: sliceDelta,
      };
    }
    return empty(memoryLimitBytes, sliceDelta);
  } catch {
    return empty();
  }
}
function parseCpuList(text: string): string | null {
  const ids: number[] = [];
  for (const part of text.trim().split(",")) {
    const token = part.trim();
    if (!token) continue;
    const dash = token.indexOf("-");
    if (dash >= 0) {
      const start = Number(token.slice(0, dash).trim()),
        end = Number(token.slice(dash + 1).trim());
      if (
        !Number.isInteger(start) ||
        !Number.isInteger(end) ||
        start < 0 ||
        end < start ||
        end - start > 4096
      )
        return null;
      for (let i = start; i <= end; i += 1) ids.push(i);
    } else {
      const n = Number(token);
      if (!Number.isInteger(n) || n < 0) return null;
      ids.push(n);
    }
  }
  if (!ids.length) return null;
  ids.sort((a, b) => a - b);
  return [...new Set(ids)].join(",");
}

function readTrimmed(path: string): string | null {
  try {
    const text = readFileSync(path, "utf8").trim();
    return text.length > 0 ? text : null;
  } catch {
    return null;
  }
}

export function cpuTopology(options?: {
  sysRoot?: string;
  procRoot?: string;
  logicalCpus?: number;
}): { cpu_cores: number; cpu_threads: number } {
  const sysRoot = options?.sysRoot ?? "/sys",
    procRoot = options?.procRoot ?? "/proc",
    threads = Math.max(1, Math.floor(options?.logicalCpus ?? (cpus().length || 1)));
  let physical: number | null = null;
  try {
    const cpuRoot = join(sysRoot, "devices/system/cpu"),
      siblingGroups = new Set<string>(),
      coreTuples = new Set<string>();
    for (const entry of readdirSync(cpuRoot)) {
      if (!/^cpu\d+$/.test(entry)) continue;
      const dir = join(cpuRoot, entry);
      if (readTrimmed(join(dir, "online")) === "0") continue;
      const topo = join(dir, "topology"),
        siblings =
          readTrimmed(join(topo, "core_cpus_list")) ??
          readTrimmed(join(topo, "thread_siblings_list"));
      const canonical = siblings ? parseCpuList(siblings) : null;
      if (canonical) siblingGroups.add(canonical);
      const coreId = readTrimmed(join(topo, "core_id"));
      if (coreId !== null) {
        const pkg = readTrimmed(join(topo, "physical_package_id")) ?? "0",
          die = readTrimmed(join(topo, "die_id")) ?? "0",
          cluster = readTrimmed(join(topo, "cluster_id")) ?? "0";
        coreTuples.add(`${pkg}:${die}:${cluster}:${coreId}`);
      }
    }
    if (siblingGroups.size > 0) physical = siblingGroups.size;
    else if (coreTuples.size > 0) physical = coreTuples.size;
  } catch {
    /* sysfs topology unavailable; fall back to /proc/cpuinfo */
  }
  if (physical === null) {
    try {
      const text = readFileSync(join(procRoot, "cpuinfo"), "utf8"),
        corePairs = new Set<string>(),
        socketCores = new Map<string, number>();
      let phys: string | null = null,
        core: string | null = null,
        coresCount: number | null = null;
      const flush = () => {
        const pkg = phys ?? "0";
        if (core !== null) corePairs.add(`${pkg}:${core}`);
        if (coresCount !== null && coresCount > 0 && !socketCores.has(pkg))
          socketCores.set(pkg, coresCount);
        phys = null;
        core = null;
        coresCount = null;
      };
      for (const line of text.split("\n")) {
        const trimmed = line.trim();
        if (!trimmed) {
          flush();
          continue;
        }
        const colon = trimmed.indexOf(":");
        if (colon < 0) continue;
        const key = trimmed.slice(0, colon).trim(),
          val = trimmed.slice(colon + 1).trim();
        if (key === "physical id" && val) phys = val;
        else if (key === "core id" && val) core = val;
        else if (key === "cpu cores") {
          const parsed = Number.parseInt(val, 10);
          if (Number.isInteger(parsed) && parsed > 0) coresCount = parsed;
        }
      }
      flush();
      if (corePairs.size > 0) physical = corePairs.size;
      else if (socketCores.size > 0) {
        const sum = [...socketCores.values()].reduce((acc, n) => acc + n, 0);
        if (sum > 0) physical = sum;
      }
    } catch {
      /* /proc/cpuinfo unavailable; fall back to logical thread count */
    }
  }
  const cores = Math.min(threads, Math.max(1, physical ?? threads));
  return { cpu_cores: cores, cpu_threads: threads };
}

export async function sample(): Promise<Json> {
  const mem = Object.fromEntries(
    readFileSync("/proc/meminfo", "utf8")
      .trim()
      .split("\n")
      .map((s) => [s.split(":")[0], Number(s.trim().split(/\s+/)[1]) * 1024]),
  );
  const cpu = (readFileSync("/proc/stat", "utf8").split("\n")[0] || "")
      .trim()
      .split(/\s+/)
      .slice(1, 9)
      .map(Number),
    pressure: Record<string, Record<string, number>> = {};
  for (const line of readFileSync("/proc/pressure/memory", "utf8").trim().split("\n")) {
    const [name, ...values] = line.split(/\s+/);
    if (name)
      pressure[name] = Object.fromEntries(
        values.map((v) => {
          const [k, n] = v.split("=");
          return [k, Number(n)];
        }),
      );
  }
  const table = processes(),
    value = ledger(),
    reserved = Object.values(liveLegacy(value, table)).reduce((n, p) => n + p.reserved, 0);
  const uncontained = new Set<number>();
  for (const owner of Object.values(value.units)) {
    const p = table.get(owner.pid);
    if (p && p.started === owner.started && !insideBudget(p)) uncontained.add(p.pid);
  }
  if (hooks)
    for (const record of await hooks.catalog()) {
      if (record.provider !== "codex" || !record.pane_id) continue;
      try {
        const owner = hooks.readRegistry(record.pane_id),
          p = table.get(owner.pid);
        if (p && p.started === owner.start_ticks && !insideBudget(p)) uncontained.add(p.pid);
      } catch {
        /* stale registries are not live owners */
      }
    }
  const manager = await userManagerCgroup(table.get(process.pid)?.cgroup),
    budget = join("/sys/fs/cgroup", manager, "kite.slice", SLICE),
    events = pairs(join(budget, "memory.events")),
    stats = pairs(join(budget, "cpu.stat")),
    memory = pairs(join(budget, "memory.stat")),
    current = readInteger(join(budget, "memory.current"));
  const topology = cpuTopology();
  return {
    sampled_at_ms: Date.now(),
    cpu_total_ticks: cpu.reduce((n, v) => n + v, 0),
    cpu_idle_ticks: (cpu[3] || 0) + (cpu[4] || 0),
    cpu_cores: topology.cpu_cores,
    cpu_threads: topology.cpu_threads,
    load_average: loadavg(),
    memory_total_bytes: mem.MemTotal ?? 0,
    memory_available_bytes: mem.MemAvailable ?? 0,
    swap_total_bytes: mem.SwapTotal ?? 0,
    swap_used_bytes: (mem.SwapTotal || 0) - (mem.SwapFree || 0),
    memory_pressure_some: pressure.some?.avg10 ?? 0,
    memory_pressure_full: pressure.full?.avg10 ?? 0,
    agent_current_bytes: current,
    agent_reclaimable_bytes: reclaimableMemory(current, memory),
    agent_reserved_bytes: reserved,
    agent_effective_limit_bytes: readInteger(join(budget, "memory.max")),
    agent_cpu_usage_usec: stats.usage_usec ?? 0,
    agent_process_count: [...table.values()].filter(insideBudget).length,
    agent_oom_kills: events.oom_kill ?? 0,
    agent_high_events: events.high ?? 0,
    uncontained_owners: uncontained.size,
    enforced: existsSync(budget) && readInteger(join(budget, "memory.max")) > 0,
    processes: [...table.values()]
      .sort((a, b) => b.rss - a.rss)
      .slice(0, 8)
      .map((p) => ({
        pid: p.pid,
        name: p.name,
        started: p.started,
        cpu_ticks: p.ticks,
        memory_bytes: p.rss,
        managed: insideBudget(p),
      })),
  };
}
export function resolveKiteNodeBinary(env: NodeJS.ProcessEnv = process.env): string {
  const configured = env.KITE_NODE_BIN?.trim();
  if (configured && isAbsolute(configured) && !configured.includes("\0")) return configured;
  return join(home(), ".local/bin/kite-node");
}
export function nativeExecHarnessCommand(
  pane: string,
  command: string[],
  options?: {
    delegateScope?: boolean;
    platform?: NodeJS.Platform;
    env?: NodeJS.ProcessEnv;
    exists?: (path: string) => boolean;
  },
): string[] | undefined {
  const platform = options?.platform ?? process.platform;
  const env = options?.env ?? process.env;
  if (platform !== "linux" || env.KITE_NODE_EXEC_HARNESS !== "1") return undefined;
  const nodeBin = resolveKiteNodeBinary(env);
  if (!(options?.exists ?? existsSync)(nodeBin)) return undefined;
  return [
    nodeBin,
    "exec-harness",
    "--pane",
    pane,
    ...(options?.delegateScope ? ["--delegate"] : []),
    "--",
    ...command,
  ];
}
export async function node(...args: string[]): Promise<Json> {
  return JSON.parse((await run([resolveKiteNodeBinary(), ...args])).stdout.toString()) as Json;
}
export async function ready(owner: OwnerIdentity): Promise<void> {
  if (owner.budget_unit)
    try {
      await node("resource-ready", "--pid", String(owner.pid));
    } catch {
      /* startup reservation expires during handover */
    }
}
export async function reserveExisting(owner: OwnerIdentity): Promise<void> {
  if (process.env.KITE_AGENT_RESOURCE_CONTROL !== "1") return;
  const admission = object(
    await node("resource-admit", "--pane", owner.pane, "--pid", String(owner.pid)),
  );
  check(admission.allowed, "agent resource admission denied");
}
export async function admit(
  pane: string,
  pid: number,
  shellPid?: number,
  options?: { delegateScope?: boolean },
): Promise<OwnerIdentity> {
  if (process.platform === "darwin") {
    const ticks = startTicks(pid);
    check(ticks, "agent process identity unavailable");
    return { pane, pid, start_ticks: ticks, registry_managed: false };
  }
  const admission = object(await node("resource-admit", "--pane", pane, "--pid", String(pid)));
  check(admission.allowed, "agent resource admission denied");
  const ticks = startTicks(pid);
  check(ticks, "resource owner unavailable");
  const owner: OwnerIdentity = {
    pane,
    pid,
    start_ticks: ticks,
    registry_managed: false,
    ...(pid === process.pid ? { bootstrap_pid: pid } : {}),
    ...(shellPid ? { shell_pid: shellPid } : {}),
    ...(options?.delegateScope ? { delegate_scope: true } : {}),
  };
  await configure(
    integer(admission.limit_bytes),
    integer(admission.high_bytes),
    "",
    false,
    [owner, processTree([pid, ...(shellPid ? [shellPid] : [])])],
    { preferLockedBudget: true },
  );
  return { ...owner, budget_unit: scopeName(pane, pid, ticks) };
}
export async function execBudgeted(
  pane: string,
  command: string[],
  shellPid?: number,
  options?: { delegateScope?: boolean },
): Promise<never> {
  await admit(pane, process.pid, shellPid, options);
  return exec(command);
}
export const budgetCommand = (
  pane: string,
  command: string[],
  options?: { delegateScope?: boolean },
) =>
  nativeExecHarnessCommand(pane, command, options) ??
  selfCommand(
    "resources",
    "exec-harness",
    "--pane",
    pane,
    ...(options?.delegateScope ? ["--delegate"] : []),
    "--",
    ...command,
  );
