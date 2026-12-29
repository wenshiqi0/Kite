import {
  closeSync,
  existsSync,
  fstatSync,
  openSync,
  readFileSync,
  readSync,
  realpathSync,
  statSync,
} from "node:fs";
import { basename, isAbsolute, join } from "node:path";
import { budgetCommand, ready, scopeName } from "@kite/platform";
import {
  array,
  check,
  isManagedProvider,
  type Json,
  json,
  type ManagedProvider,
  type NativeOptions,
  type ObjectValue,
  object,
  optionalString,
  PROVIDERS,
  parse,
  type SessionRecord,
  string,
  UUID,
} from "@kite/protocol";
import {
  atomic,
  home,
  locked,
  privateDir,
  processArgv,
  readJson,
  run,
  selfCommand,
  sha256,
  sleep,
  startTicks,
} from "@kite/runtime";
import { listening, nativeModelId, requestJson } from "@kite/runtime/socket";
import {
  hasAnyPinnedCwdField,
  hasLiveHarnessProcess,
  hasMalformedPinnedCwdFields,
  isLegacyPreProtocol2State,
  isRecordedOwnerLive,
  isValidProtocol2State,
  type PinnedCwdIdentity,
  readStateFile,
  recoverInterruptedHarness,
  sanitizePinnedCwdIdentity,
  socketListening,
} from "./harness-recovery";
import { clearCallerBinding } from "./kite-context";
import { historyRows } from "./managed-history";
import { connectNative, waitForAdapterExit } from "./native";
import { ANTIGRAVITY_INITIALIZATION_TIMEOUT_MS } from "./native/antigravity";
export const HARNESS_STARTUP_TIMEOUT_EXIT = 124;
const resolveExecutable = (name: string) => Bun.which(name, { PATH: process.env.PATH ?? "" });
export const harnessRoot = () => {
  const path = process.env.KITE_HARNESS_STATE_DIR || join(home(), ".local/state/kite/harnesses");
  check(isAbsolute(path), "harness state directory must be absolute");
  return privateDir(path);
};
export const harnessDirectory = (thread: string) => {
  check(UUID.test(thread), "invalid harness reference");
  return join(harnessRoot(), thread);
};
export function newHarnessThread(id: string): string {
  const digest = sha256(id);
  return [
    digest.slice(0, 8),
    digest.slice(8, 12),
    digest.slice(12, 16),
    digest.slice(16, 20),
    digest.slice(20, 32),
  ].join("-");
}
export interface HarnessInfo {
  id: string;
  thread: string;
  provider: ManagedProvider;
  route: string;
  cwd: string;
  title: string;
  command: string[];
  model: string;
}
export function harnessInfo(value: unknown): HarnessInfo {
  const r = object(value);
  check(isManagedProvider(r.provider), "invalid harness provider");
  return {
    id: string(r.id),
    thread: string(r.thread),
    provider: r.provider,
    route: optionalString(r.route),
    cwd: string(r.cwd),
    title: optionalString(r.title),
    command: array(r.command).map(string),
    model: string(r.model),
  };
}
export function configuration(provider: ManagedProvider): {
  command: string[];
  model: string;
  route: string;
} {
  const prefix = `KITE_${provider.toUpperCase()}`;
  check(process.env[`KITE_ENABLE_${provider.toUpperCase()}`] === "1", "harness is not enabled");
  const model =
    provider === "antigravity"
      ? ""
      : provider === "pi"
        ? process.env[`${prefix}_MODEL`] || ""
        : process.env[`${prefix}_MODEL`] || "deepseek-v4-flash";
  const route =
    provider === "antigravity"
      ? ""
      : provider === "pi"
        ? process.env[`${prefix}_PROVIDER`] || ""
        : process.env[`${prefix}_PROVIDER`] ||
          (provider === "dsh" ? "deepseek-official" : "deepseek");
  const override = process.env[`${prefix}_COMMAND`];
  const command = override
    ? array(parse(override)).map(string)
    : provider === "dsh"
      ? ["dsh", "--profile", "acp"]
      : provider === "antigravity"
        ? ["agy", "acp"]
        : provider === "pi"
          ? ["pi", "--mode", "rpc"]
          : [
              "ply",
              "acp",
              "--approval-mode",
              "ask",
              "--model",
              model,
              ...(process.env.KITE_PLY_PROVIDER ? ["--mimo-provider", route] : []),
            ];
  check(
    command.length > 0 &&
      command.length <= 24 &&
      command.every((s) => s.length > 0 && !s.includes("\0")),
    "invalid harness command",
  );
  const executable =
    resolveExecutable(string(command[0])) ??
    (provider === "antigravity" && !override
      ? resolveExecutable(join(home(), ".local/bin/agy"))
      : provider === "pi" && !override
        ? resolveExecutable(join(home(), ".local/bin/pi"))
        : null);
  check(executable, "harness executable unavailable");
  return { command: [executable, ...command.slice(1)], model, route };
}
export const PROBE_CACHE_TTL_MS = 5 * 60 * 1000;
export const PROBE_INVENTORY_CACHE_TTL_MS = 10 * 60 * 1000;
const PROBE_LOCK_TIMEOUT_MS = 45_000;
const PROBE_ENV_KEYS = new Set([
  "HOME",
  "PATH",
  "DEEPSEEK_API_KEY",
  "MIMO_API_KEY",
  "DSH_HOME",
  "GEMINI_API_KEY",
  "AGY_ADC_AUTH",
  "PI_CODING_AGENT_DIR",
  "PI_CODING_AGENT_SESSION_DIR",
  "PI_OFFLINE",
  "OPENAI_API_KEY",
  "ANTHROPIC_API_KEY",
  "ANTHROPIC_OAUTH_TOKEN",
  "ANTHROPIC_AUTH_TOKEN",
  "AWS_PROFILE",
  "AWS_REGION",
  "HTTP_PROXY",
  "http_proxy",
  "HTTPS_PROXY",
  "https_proxy",
  "ALL_PROXY",
  "all_proxy",
  "NO_PROXY",
  "no_proxy",
]);
const inFlightProbes = new Map<string, Promise<Json[]>>();

function healthEndpoint(
  provider: Exclude<ManagedProvider, "antigravity" | "pi">,
  model: string,
): { key: string; endpoint: string } {
  const prefix = `KITE_${provider.toUpperCase()}`,
    key = process.env[model.startsWith("mimo-") ? "MIMO_API_KEY" : "DEEPSEEK_API_KEY"];
  check(key, "harness model credential unavailable");
  let endpoint = process.env[`${prefix}_HEALTH_URL`];
  if (!endpoint) {
    check(
      ["deepseek-official", "deepseek"].includes(process.env[`${prefix}_PROVIDER`] || "deepseek"),
      "custom model routes require a matching health URL",
    );
    endpoint = "https://api.deepseek.com/v1/models";
  }
  const url = new URL(endpoint);
  check(
    !url.username &&
      !url.password &&
      (url.protocol === "https:" ||
        (url.protocol === "http:" && ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname))),
    "invalid harness health URL",
  );
  return { key, endpoint };
}
async function modelIds(
  provider: Exclude<ManagedProvider, "antigravity" | "pi">,
  model: string,
): Promise<Set<string>> {
  const { key, endpoint } = healthEndpoint(provider, model);
  const rows = object(
    await requestJson(endpoint, {
      headers: {
        Authorization: `Bearer ${key}`,
        ...(model.startsWith("mimo-") ? { "api-key": key } : {}),
      },
    }),
  );
  const ids = new Set(
    array(rows.data)
      .map(object)
      .map((r) => string(r.id)),
  );
  check(ids.has(model), "harness model unavailable");
  return ids;
}
export async function connectHarness(
  provider: ManagedProvider,
  options: NativeOptions,
  signal?: AbortSignal,
) {
  // Validate the route alongside the local CLI handshake. Neither a new
  // session nor a resume is allowed to race the model availability check.
  let catalog: Set<string> | undefined;
  const native = await connectNative(
    provider,
    options,
    async () => {
      if (provider !== "antigravity" && provider !== "pi")
        catalog = await modelIds(provider, options.model);
    },
    signal,
  );
  try {
    const available = catalog;
    if (available) {
      native.models = native.models.filter((r) => available.has(nativeModelId(r.model)));
      check(
        native.models.some((r) => r.model === native.currentModel),
        "active harness model unavailable",
      );
    }
    return native;
  } catch (error) {
    native.close();
    await waitForAdapterExit(native);
    throw error;
  }
}
async function probe(provider: ManagedProvider): Promise<void> {
  const native = await connectHarness(provider, {
    ...configuration(provider),
    cwd: home(),
    inspect: true,
    event: () => {},
    permission: () => {},
    persist: () => {},
  });
  native.close();
}
function fileFingerprint(path: string): ObjectValue | null {
  try {
    const info = statSync(path);
    let target = path;
    try {
      target = realpathSync(path);
    } catch {
      /* keep original path if realpath fails */
    }
    return {
      path,
      realpath: target,
      dev: info.dev,
      ino: info.ino,
      mode: info.mode,
      size: info.size,
      mtimeMs: info.mtimeMs,
      ctimeMs: info.ctimeMs,
    };
  } catch {
    return null;
  }
}
function providerFingerprint(p: (typeof PROVIDERS)[number]): Json {
  if (isManagedProvider(p)) {
    try {
      const conf = configuration(p);
      const script =
        conf.command.length > 1 && isAbsolute(string(conf.command[1]))
          ? fileFingerprint(string(conf.command[1]))
          : null;
      return {
        enabled: true,
        command: conf.command,
        model: conf.model,
        route: conf.route,
        binary: fileFingerprint(string(conf.command[0])),
        ...(script ? { script } : {}),
      };
    } catch {
      return { enabled: false };
    }
  }
  const executable = resolveExecutable(p);
  return { binary: executable ? fileFingerprint(executable) : null };
}
function probeCacheFile(checkAntigravityAuth: boolean): string {
  const env = Object.entries(process.env)
    .filter(([key]) => key.startsWith("KITE_") || PROBE_ENV_KEYS.has(key))
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  const binaries = PROVIDERS.map((p) => [p, providerFingerprint(p)]);
  const key = sha256(
    JSON.stringify({
      version: 2,
      platform: process.platform,
      mode: checkAntigravityAuth ? "live" : "inventory",
      env,
      binaries,
    }),
  );
  return join(harnessRoot(), `probe-${checkAntigravityAuth ? "" : "inventory-"}${key}.json`);
}
function readCachedProviders(file: string, ttlMs: number): Json[] | null {
  try {
    const value = object(readJson(file));
    const age = Date.now() - Number(value.at);
    if (Number.isFinite(age) && age >= 0 && age < ttlMs) return array(value.rows);
  } catch {
    /* probe current configuration */
  }
  return null;
}
export async function providers({
  checkAntigravityAuth = true,
  cacheTtlMs,
}: {
  checkAntigravityAuth?: boolean;
  cacheTtlMs?: number;
} = {}): Promise<Json[]> {
  const ttlMs =
    cacheTtlMs ?? (checkAntigravityAuth ? PROBE_CACHE_TTL_MS : PROBE_INVENTORY_CACHE_TTL_MS);
  const file = probeCacheFile(checkAntigravityAuth);
  const cached = readCachedProviders(file, ttlMs);
  if (cached) return cached;
  const existing = inFlightProbes.get(file);
  if (existing) return existing;
  const runProbe: Promise<Json[]> = locked(
    `${file}.lock`,
    async () => {
      const fresh = readCachedProviders(file, ttlMs);
      if (fresh) return fresh;
      const rows = await Promise.all(
        PROVIDERS.map(async (p) => {
          try {
            // Passive scans validate static configuration only; never cold-spawn
            // managed ACP handshakes or OS credential prompts on background polls.
            if (isManagedProvider(p)) {
              if (!checkAntigravityAuth) {
                const conf = configuration(p);
                if (p !== "antigravity" && p !== "pi") healthEndpoint(p, conf.model);
              } else {
                await probe(p);
              }
            } else if (!resolveExecutable(p)) return null;
            if (p === "codex" && process.platform === "darwin") {
              const version = (
                await run(["codex", "--version"], { timeout: 10000 })
              ).stdout.toString();
              const match = /(\d+)\.(\d+)\.(\d+)/.exec(version);
              if (!match || (Number(match[1]) === 0 && Number(match[2]) < 166)) return null;
            }
            return {
              id: p,
              managed_chat: p !== "claude",
              models: p !== "claude",
              attachments: p !== "claude",
              skills: p === "codex" || p === "antigravity" || p === "pi",
              usage: p === "codex" || p === "antigravity",
              pause: process.platform === "linux" && (p === "codex" || p === "claude"),
              terminal: p === "codex" || p === "claude",
              release: p !== "claude",
            };
          } catch {
            return null;
          }
        }),
      );
      const result = rows.filter((r) => r !== null);
      atomic(file, { at: Date.now(), rows: result });
      return result;
    },
    PROBE_LOCK_TIMEOUT_MS,
  ).finally(() => {
    if (inFlightProbes.get(file) === runProbe) inFlightProbes.delete(file);
  });
  inFlightProbes.set(file, runProbe);
  return runProbe;
}
export function effectiveHarnessCwd(info: HarnessInfo, state?: ObjectValue): string {
  const pinned = sanitizePinnedCwdIdentity(state);
  return pinned?.cwd ?? info.cwd;
}
export function pinnedHarnessCwd(record: SessionRecord): PinnedCwdIdentity | undefined {
  const ref = record.reference;
  if (ref?.source !== "kite:harness" || !UUID.test(ref.value)) return undefined;
  const dir = harnessDirectory(ref.value);
  const stateFile = readStateFile(dir);
  if (!stateFile.exists) {
    if (existsSync(join(dir, "owner.sock"))) {
      throw new Error("pinned session working directory unavailable");
    }
    return undefined;
  }
  if (!stateFile.valid || !stateFile.value) {
    throw new Error("pinned session working directory unavailable");
  }
  const state = stateFile.value;
  const pinned = sanitizePinnedCwdIdentity(state);
  if (!pinned) {
    if (hasAnyPinnedCwdField(state)) {
      throw new Error("pinned session working directory unavailable");
    }
    if (!isValidProtocol2State(state) && !isLegacyPreProtocol2State(state)) {
      throw new Error("pinned session working directory unavailable");
    }
    if (
      state.protocol === 2 &&
      (state.native_created !== undefined ||
        state.native_delivered !== undefined ||
        state.legacy_migration_pending !== undefined) &&
      existsSync(dir)
    ) {
      throw new Error("pinned session working directory unavailable");
    }
    return undefined;
  }
  if (hasMalformedPinnedCwdFields(state, pinned)) {
    throw new Error("pinned session working directory unavailable");
  }
  return pinned;
}
export function harnessAgent(info: HarnessInfo, state: ObjectValue): ObjectValue {
  const terminal = `kite-harness-${info.thread}`;
  return {
    terminal_id: terminal,
    pane_id: terminal,
    tab_id: terminal,
    workspace_id: terminal,
    name: info.title,
    title: null,
    agent: info.provider,
    cwd: effectiveHarnessCwd(info, state),
    agent_status: state.status ?? "idle",
    revision: state.revision ?? 1,
    state_change_seq: state.revision ?? 1,
    launch_pending: false,
    interactive_ready: true,
    agent_session: { source: "kite:harness", agent: info.provider, kind: "id", value: info.thread },
    runtime: {
      backend: "kite_harness",
      handle: terminal,
      workspace_id: terminal,
      owner_id: info.thread,
    },
  };
}
export async function harnessAgents(records: SessionRecord[]): Promise<ObjectValue[]> {
  const result: ObjectValue[] = [];
  for (const r of records) {
    const ref = r.reference;
    if (ref?.source !== "kite:harness") continue;
    try {
      const path = harnessDirectory(ref.value);
      const socket = join(path, "owner.sock");
      // Passive inventory only. Lifecycle actions still require a definitive socket probe.
      if (!existsSync(socket) || !(await listening(socket))) continue;
      result.push(
        harnessAgent(
          harnessInfo(readJson(join(path, "session.json"))),
          object(readJson(join(path, "state.json"))),
        ),
      );
    } catch {
      /* saved owner is unavailable */
    }
  }
  return result;
}
export async function openHarness(record: SessionRecord): Promise<ObjectValue> {
  check(isManagedProvider(record.provider), "unsupported managed provider");
  const reference = record.reference;
  check(
    !reference ||
      (reference.source === "kite:harness" &&
        reference.agent === record.provider &&
        reference.kind === "id"),
    "invalid managed session reference",
  );
  // A retry can find the same owner even if startup succeeded after its caller disconnected.
  const conf = configuration(record.provider),
    thread = reference?.value ?? newHarnessThread(record.id),
    path = privateDir(harnessDirectory(thread));
  const info: HarnessInfo = {
    id: record.id,
    thread,
    provider: record.provider,
    cwd: record.cwd || home(),
    title: record.title,
    ...conf,
  };
  const existing = await locked(join(path, "owner.lock"), async (): Promise<ObjectValue | null> => {
    if (await socketListening(join(path, "owner.sock"))) {
      const savedInfo = harnessInfo(readJson(join(path, "session.json")));
      check(
        savedInfo.id === record.id &&
          savedInfo.provider === record.provider &&
          savedInfo.thread === thread,
        "harness identity mismatch",
      );
      const state = object(readJson(join(path, "state.json")));
      if (state.protocol === 2) return harnessAgent(savedInfo, state);
      check(
        !["working", "blocked"].includes(String(state.status)),
        "legacy harness turn is active; finish it before migration",
      );
      const pid = Number(state.pid),
        ticks = string(state.start_ticks);
      check(startTicks(pid) === ticks, "harness owner identity changed");
      const argv = processArgv(pid);
      check(
        argv.includes(thread) &&
          argv.some((arg) => basename(arg).startsWith("kite_harness_runtime.")),
        "legacy owner identity mismatch",
      );
      process.kill(pid, "SIGTERM");
      for (let i = 0; i < 80 && startTicks(pid) === ticks; i++) await sleep(50);
      check(startTicks(pid) !== ticks, "legacy owner did not stop");
    }
    const sessionFile = join(path, "session.json");
    if (existsSync(sessionFile)) {
      const savedInfo = harnessInfo(readJson(sessionFile));
      check(
        savedInfo.id === record.id &&
          savedInfo.provider === record.provider &&
          savedInfo.thread === thread,
        "harness identity mismatch",
      );
    }
    const stateFile = readStateFile(path);
    if (stateFile.exists) {
      const ownerAlive =
        stateFile.valid && stateFile.value
          ? isRecordedOwnerLive(stateFile.value, thread)
          : hasLiveHarnessProcess(thread);
      check(!ownerAlive, "existing harness owner is unavailable; inspect it before restoring");
    } else if (existsSync(join(path, "history.jsonl")) || existsSync(join(path, "queued.json"))) {
      check(
        !hasLiveHarnessProcess(thread),
        "existing harness owner is unavailable; inspect it before restoring",
      );
    }
    await recoverInterruptedHarness(path, stateFile);
    atomic(sessionFile, info);
    return null;
  });
  if (existing) return existing;
  let command = selfCommand("harness-owner", thread);
  const budgeted = process.env.KITE_AGENT_RESOURCE_CONTROL === "1";
  if (budgeted) command = budgetCommand(`kite-harness-${thread}`, command);
  const log = openSync(join(path, "owner.log"), "a", 0o600);
  const env = { ...process.env };
  clearCallerBinding(env);
  const child = Bun.spawn(command, {
    stdin: "ignore",
    stdout: "ignore",
    stderr: log,
    env,
    detached: true,
  });
  closeSync(log);
  child.unref();
  // Leave time for the owner to start and relay the provider's timeout after cleanup.
  const startupTimeoutMs =
    record.provider === "antigravity" ? ANTIGRAVITY_INITIALIZATION_TIMEOUT_MS + 10_000 : 30_000;
  const deadline = performance.now() + startupTimeoutMs;
  while (performance.now() < deadline) {
    if (child.exitCode === HARNESS_STARTUP_TIMEOUT_EXIT) break;
    check(
      child.exitCode === null && child.signalCode === null,
      "harness owner initialization failed",
    );
    if (await socketListening(join(path, "owner.sock"))) {
      if (budgeted) {
        const ticks = startTicks(child.pid);
        check(ticks, "harness owner exited");
        await ready({
          pane: `kite-harness-${thread}`,
          pid: child.pid,
          start_ticks: ticks,
          budget_unit: scopeName(`kite-harness-${thread}`, child.pid, ticks),
        });
      }
      return harnessAgent(info, object(readJson(join(path, "state.json"))));
    }
    await sleep(40);
  }
  throw new Error(
    `Timed out waiting for ${record.provider} during session initialization. Check the host's network and proxy.`,
  );
}
export function migrationContext(path: string, byteLimit?: number): string | undefined {
  const file = join(path, "history.jsonl");
  if (!existsSync(file)) return undefined;
  let raw: Buffer;
  if (byteLimit !== undefined) {
    check(
      Number.isSafeInteger(byteLimit) && byteLimit >= 0,
      "invalid migration context byte limit",
    );
    if (byteLimit === 0) return undefined;
    const fd = openSync(file, "r");
    try {
      const size = fstatSync(fd).size;
      const limit = Math.min(size, byteLimit);
      check(limit <= 2 * 1024 * 1024, "migration context exceeds limit");
      raw = Buffer.allocUnsafe(limit);
      let offset = 0;
      while (offset < limit) {
        const n = readSync(fd, raw, offset, limit - offset, offset);
        if (n <= 0) break;
        offset += n;
      }
      if (offset < limit) raw = raw.subarray(0, offset);
    } finally {
      closeSync(fd);
    }
  } else {
    check(statSync(file).size <= 2 * 1024 * 1024, "migration context exceeds limit");
    raw = readFileSync(file);
  }
  const previous = historyRows(raw.toString().split("\n"), true, true).map((row) => row.payload);
  if (previous.length === 0 && byteLimit !== undefined) return undefined;
  const result = JSON.stringify(previous);
  check(Buffer.byteLength(result) <= 512 * 1024, "migration context exceeds limit");
  return result;
}
export const infoJson = (info: HarnessInfo): Json => json(info);
