import { basename, isAbsolute } from "node:path";
import {
  array,
  check,
  type Json,
  type ObjectValue,
  object,
  optionalString,
  string,
  UUID,
} from "@kite/protocol";
import { run } from "@kite/runtime";
import { hcInventory, hcRequest, localForeground } from "./herdr-core";

export type TerminalBackendKind = "herdr_core" | "none";
const RUNTIME_BACKENDS = ["herdr_core", "kite_harness", "direct"] as const;
export type RuntimeBackendKind = (typeof RUNTIME_BACKENDS)[number];

export interface RuntimeAttachment {
  backend: RuntimeBackendKind;
  handle: string;
  workspace_id?: string;
  owner_id?: string;
}

const DIRECT_CODEX_HANDLE = /^codex:[0-9a-fA-F-]{36}$/;
const HC_ID = /^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;

function hasControlChar(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code < 32 || code === 127) return true;
  }
  return false;
}

export function detectTerminalBackend(binary: string | null | undefined): TerminalBackendKind {
  const trimmed = (binary ?? "").trim();
  if (!trimmed || trimmed === "none") return "none";
  const base = basename(trimmed);
  if (base === "hc" || base === "herdr-core") return "herdr_core";
  return "none";
}

export function isHerdrCoreHandle(handle: string | null | undefined): boolean {
  return typeof handle === "string" && handle.startsWith("hc:") && HC_ID.test(handle.slice(3));
}

export function isDirectCodexHandle(handle: string | null | undefined): boolean {
  return (
    typeof handle === "string" &&
    DIRECT_CODEX_HANDLE.test(handle) &&
    UUID.test(handle.slice("codex:".length))
  );
}

export function isValidOwnerHandle(handle: string | null | undefined): boolean {
  return isHerdrCoreHandle(handle) || isDirectCodexHandle(handle);
}

export function hcRawId(handle: string): string {
  check(isHerdrCoreHandle(handle), "invalid herdr-core terminal handle");
  return handle.slice("hc:".length);
}

export function isRuntimeBackend(backend: string): backend is RuntimeBackendKind {
  return RUNTIME_BACKENDS.some((name) => name === backend);
}

export function normalizeRuntimeAttachment(value: unknown): RuntimeAttachment | undefined {
  if (value === undefined || value === null) return undefined;
  const row = object(value);
  const backend = string(row.backend);
  check(isRuntimeBackend(backend), "invalid runtime backend");
  const handle = string(row.handle).trim();
  check(
    handle.length > 0 && handle.length <= 256 && !hasControlChar(handle),
    "invalid runtime handle",
  );
  check(
    backend === "herdr_core"
      ? HC_ID.test(handle)
      : backend === "direct"
        ? isDirectCodexHandle(handle)
        : handle.startsWith("kite-harness-"),
    "runtime handle does not match backend",
  );
  const workspaceId = optionalString(row.workspace_id).trim();
  const ownerId = optionalString(row.owner_id).trim();
  if (workspaceId) {
    check(
      workspaceId.length <= 128 && !hasControlChar(workspaceId),
      "invalid runtime workspace_id",
    );
  }
  if (ownerId) {
    check(ownerId.length <= 128 && !hasControlChar(ownerId), "invalid runtime owner_id");
  }
  return {
    backend,
    handle,
    ...(workspaceId ? { workspace_id: workspaceId } : {}),
    ...(ownerId ? { owner_id: ownerId } : {}),
  };
}

export function runtimeAttachmentFromAgent(
  agent: ObjectValue,
  fallbackHandle?: string,
  ownerId?: string,
): RuntimeAttachment | undefined {
  if (agent.runtime && typeof agent.runtime === "object" && !Array.isArray(agent.runtime)) {
    const parsed = normalizeRuntimeAttachment(agent.runtime);
    if (parsed) {
      return ownerId && !parsed.owner_id ? { ...parsed, owner_id: ownerId } : parsed;
    }
  }
  const handle =
    optionalString(agent.pane_id) || optionalString(agent.terminal_id) || (fallbackHandle ?? "");
  if (!handle) return undefined;
  const workspaceId = optionalString(agent.workspace_id) || undefined;
  if (handle.startsWith("kite-harness-")) {
    return {
      backend: "kite_harness",
      handle,
      ...(workspaceId ? { workspace_id: workspaceId } : {}),
      ...(ownerId ? { owner_id: ownerId } : {}),
    };
  }
  if (isHerdrCoreHandle(handle)) {
    return {
      backend: "herdr_core",
      handle: hcRawId(handle),
      ...(workspaceId ? { workspace_id: workspaceId } : {}),
      ...(ownerId ? { owner_id: ownerId } : {}),
    };
  }
  if (isDirectCodexHandle(handle)) {
    return {
      backend: "direct",
      handle,
      ...(ownerId ? { owner_id: ownerId } : {}),
    };
  }
  return undefined;
}

function shellQuote(arg: string): string {
  check(!arg.includes("\0"), "invalid command argument");
  return `'${arg.replace(/'/g, "'\\''")}'`;
}

/** `hc run --name` requires 1..=32 lowercase chars in `[a-z0-9_-]`. */
function normalizeHcName(label: string): string {
  const cleaned = label
    .toLowerCase()
    .replace(/[^a-z0-9_-]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 32);
  return cleaned || "kite";
}

export function knownHcProvider(value: string): "codex" | "claude" | null {
  const trimmed = value.trim().toLowerCase();
  if (!trimmed) return null;
  const base = trimmed.split("/").at(-1) ?? trimmed;
  if (base === "codex" || base.startsWith("codex ")) return "codex";
  if (base === "claude" || base.startsWith("claude ") || base === "claude-code") return "claude";
  return null;
}

function normalizeHcStatus(rawStatus: unknown, rawState?: unknown): string {
  let word = "";
  if (typeof rawStatus === "string") {
    word = rawStatus.trim().toLowerCase();
  } else if (rawStatus && typeof rawStatus === "object" && !Array.isArray(rawStatus)) {
    word = optionalString(object(rawStatus).state).trim().toLowerCase();
  }
  if (word) {
    if (["working", "running", "busy", "active"].includes(word)) return "working";
    if (
      [
        "blocked",
        "waiting",
        "waiting_approval",
        "needs_input",
        "needs_attention",
        "approval",
        "permission",
      ].includes(word)
    )
      return "blocked";
    if (["done", "completed", "exited", "stopped", "finished"].includes(word)) return "done";
    if (["failed", "error", "crashed"].includes(word)) return "failed";
    if (["idle", "ready"].includes(word)) return "idle";
  }
  const state = optionalString(rawState).trim().toLowerCase();
  if (state === "finished") return "done";
  return "idle";
}

const SHELL_NAMES = new Set(["bash", "sh", "fish", "zsh", "dash", "nu"]);

export function isShellForegroundName(name: string): boolean {
  const base = name.split("/").at(-1)?.trim() ?? "";
  return SHELL_NAMES.has(base);
}

const CODEX_ENTRYPOINT_RE =
  /^codex(?:-(?:x86_64|aarch64|arm64|linux|darwin|macos|win32)[a-z0-9._-]*)?(?:\.(?:js|mjs|cjs|exe|cmd))?$/;
const ENV_ZERO_FLAGS = new Set(["-i", "--ignore-environment"]);
const ENV_VALUE_FLAGS = new Set(["-u", "--unset", "-C", "--chdir"]);
const ENV_EQ_PREFIXES = ["--unset=", "--chdir="];

interface WrapperFlagSpec {
  zero: ReadonlySet<string>;
  value: ReadonlySet<string>;
  eqPrefixes: readonly string[];
  allowRunSubcommand?: boolean;
}

const NODE_WRAPPER_FLAGS: WrapperFlagSpec = {
  zero: new Set([
    "--no-warnings",
    "--enable-source-maps",
    "--experimental-sqlite",
    "--experimental-strip-types",
    "--no-deprecation",
    "--trace-deprecation",
    "--trace-warnings",
    "--preserve-symlinks",
    "--preserve-symlinks-main",
    "--inspect",
    "--inspect-brk",
    "--inspect-wait",
  ]),
  value: new Set([
    "-r",
    "--require",
    "--import",
    "--loader",
    "--experimental-loader",
    "-C",
    "--conditions",
    "--env-file",
    "--env-file-if-exists",
    "--title",
    "--redirect-warnings",
  ]),
  eqPrefixes: [
    "--max-old-space-size=",
    "--require=",
    "--import=",
    "--loader=",
    "--experimental-loader=",
    "--conditions=",
    "--env-file=",
    "--env-file-if-exists=",
    "--title=",
    "--redirect-warnings=",
    "--inspect=",
    "--inspect-brk=",
    "--inspect-wait=",
  ],
};

const BUN_WRAPPER_FLAGS: WrapperFlagSpec = {
  zero: new Set(["--smol", "--inspect", "--inspect-brk", "--inspect-wait"]),
  value: new Set(["-r", "--preload", "-c", "--config"]),
  eqPrefixes: ["--preload=", "--config=", "--inspect=", "--inspect-brk=", "--inspect-wait="],
  allowRunSubcommand: true,
};

const DENO_WRAPPER_FLAGS: WrapperFlagSpec = {
  zero: new Set(),
  value: new Set(),
  eqPrefixes: [],
  allowRunSubcommand: true,
};

const TSX_WRAPPER_FLAGS: WrapperFlagSpec = {
  zero: new Set(),
  value: new Set(),
  eqPrefixes: [],
};

function isCodexEntrypoint(token: string): boolean {
  if (!token || token.startsWith("-") || token.includes("://") || token.endsWith(".sock")) {
    return false;
  }
  const base = token.replaceAll("\\", "/").split("/").at(-1)?.toLowerCase() ?? "";
  return CODEX_ENTRYPOINT_RE.test(base);
}

function wrapperFlagSpec(token: string): WrapperFlagSpec | undefined {
  const base = token.replaceAll("\\", "/").split("/").at(-1)?.toLowerCase() ?? "";
  if (base === "node" || base === "nodejs" || /^node\d+(?:\.\d+)*$/.test(base)) {
    return NODE_WRAPPER_FLAGS;
  }
  if (base === "bun") return BUN_WRAPPER_FLAGS;
  if (base === "deno") return DENO_WRAPPER_FLAGS;
  if (base === "tsx") return TSX_WRAPPER_FLAGS;
  return undefined;
}

function resolveWrapperEntrypoint(argv: string[]): string | undefined {
  let i = 0;
  let spec: WrapperFlagSpec | undefined;
  const first = argv[0] ?? "";
  const firstBase = first.replaceAll("\\", "/").split("/").at(-1)?.toLowerCase() ?? "";
  if (firstBase === "env") {
    i = 1;
    while (i < argv.length) {
      const arg = argv[i] ?? "";
      if (arg === "--") {
        i += 1;
        break;
      }
      if (/^[A-Za-z_][A-Za-z0-9_]*=/.test(arg)) {
        i += 1;
        continue;
      }
      if (arg.startsWith("-")) {
        if (ENV_ZERO_FLAGS.has(arg) || ENV_EQ_PREFIXES.some((prefix) => arg.startsWith(prefix))) {
          i += 1;
          continue;
        }
        if (ENV_VALUE_FLAGS.has(arg)) {
          if (i + 1 >= argv.length) return undefined;
          i += 2;
          continue;
        }
        // Fail closed on any unrecognized `env` option (e.g. `-S` / `--split-string`).
        return undefined;
      }
      break;
    }
    const cmd = argv[i];
    if (!cmd) return undefined;
    if (isCodexEntrypoint(cmd)) return cmd;
    spec = wrapperFlagSpec(cmd);
    if (!spec) return undefined;
    i += 1;
  } else {
    spec = wrapperFlagSpec(first);
    if (!spec) return undefined;
    i = 1;
  }
  if (spec.allowRunSubcommand && argv[i] === "run") i += 1;
  while (i < argv.length) {
    const arg = argv[i] ?? "";
    if (arg === "--") return argv[i + 1];
    if (arg.startsWith("-")) {
      if (spec.zero.has(arg) || spec.eqPrefixes.some((prefix) => arg.startsWith(prefix))) {
        i += 1;
        continue;
      }
      if (spec.value.has(arg)) {
        if (i + 1 >= argv.length) return undefined;
        i += 2;
        continue;
      }
      // Fail closed on any unrecognized runtime option so its argument can never masquerade as Codex.
      return undefined;
    }
    return arg;
  }
  return undefined;
}

/**
 * True when a foreground process entry matches direct, path-named, or runtime-wrapped Codex.
 * Strictly checks executable/wrapper entrypoint identity (never `--remote` socket URIs or args).
 */
export function isCodexForegroundProcess(proc: ObjectValue, pid: number): boolean {
  if (proc.pid !== pid) return false;
  const name = optionalString(proc.name);
  if (isShellForegroundName(name)) return false;
  if (knownHcProvider(name) === "codex") return true;
  if (!Array.isArray(proc.argv) || proc.argv.length === 0) return false;
  const argv = proc.argv.filter((arg): arg is string => typeof arg === "string");
  if (argv.length !== proc.argv.length) return false;
  if (isCodexEntrypoint(argv[0] ?? "")) return true;
  const entrypoint = resolveWrapperEntrypoint(argv);
  return Boolean(entrypoint && isCodexEntrypoint(entrypoint));
}

/** True only when `pane.process_info` represents an idle shell (not a direct-launched agent). */
export function isIdleShellProcessInfo(info: ObjectValue): boolean {
  if (info.foreground_known === false) return false;
  if (info.foreground_process_group_id !== info.shell_pid) return false;
  const front = Array.isArray(info.foreground_processes)
    ? info.foreground_processes.map(object)
    : [];
  if (front.length === 0) return true;
  return front.every((p) => {
    const name = optionalString(p.name);
    if (name) return isShellForegroundName(name);
    const argv0 = Array.isArray(p.argv) && typeof p.argv[0] === "string" ? p.argv[0] : "";
    return !argv0 || isShellForegroundName(argv0);
  });
}

export function resolveTerminalForeground(
  entry: ObjectValue,
  readLocalForeground: (terminal: ObjectValue) => ObjectValue | undefined = localForeground,
): ObjectValue | undefined {
  const reported =
    entry.foreground && typeof entry.foreground === "object" && !Array.isArray(entry.foreground)
      ? object(entry.foreground)
      : undefined;
  if (!reported || isShellForegroundName(optionalString(reported.name))) {
    const fresh = readLocalForeground(entry);
    if (fresh) return fresh;
  }
  return reported;
}

function inferHcAgent(entry: ObjectValue): "codex" | "claude" | null {
  // Labels survive program exit and must never turn an idle shell into a live agent.
  if (
    entry.foreground &&
    typeof entry.foreground === "object" &&
    !Array.isArray(entry.foreground)
  ) {
    const fg = object(entry.foreground);
    const name = optionalString(fg.name).split("/").at(-1) || "";
    if (SHELL_NAMES.has(name)) return null;
    const current = knownHcProvider(name);
    if (current) return current;
  }
  if (entry.status && typeof entry.status === "object" && !Array.isArray(entry.status)) {
    const app = knownHcProvider(optionalString(object(entry.status).app));
    if (app) return app;
  }
  if (entry.labels && typeof entry.labels === "object" && !Array.isArray(entry.labels)) {
    const labeled = knownHcProvider(optionalString(object(entry.labels).kite_agent));
    if (labeled) return labeled;
  }
  for (const key of ["agent", "provider", "kind", "program", "command"] as const) {
    const val = entry[key];
    if (typeof val === "string") {
      const found = knownHcProvider(val);
      if (found) return found;
    } else if (Array.isArray(val)) {
      for (const item of val.slice(0, 2)) {
        if (typeof item === "string") {
          const found = knownHcProvider(item);
          if (found) return found;
        }
      }
    }
  }
  if (
    entry.foreground &&
    typeof entry.foreground === "object" &&
    !Array.isArray(entry.foreground)
  ) {
    const fg = object(entry.foreground);
    const fromFg = knownHcProvider(optionalString(fg.name));
    if (fromFg) return fromFg;
  }
  if (Array.isArray(entry.argv)) {
    for (const item of entry.argv.slice(0, 2)) {
      if (typeof item === "string") {
        const found = knownHcProvider(item);
        if (found) return found;
      }
    }
  }
  return null;
}

function normalizeHcTerminal(entry: ObjectValue): ObjectValue | undefined {
  // Real `herdr-core 0.1.23` (`hc ls --json` / `hc get --json`) uses `"address": "t1"`.
  const rawId = optionalString(
    entry.address || entry.id || entry.terminal_id || entry.session_id,
  ).trim();
  const id = rawId.startsWith("hc:") ? rawId.slice("hc:".length) : rawId;
  if (!HC_ID.test(id)) return undefined;
  const handle = `hc:${id}`;
  const workspaceId = optionalString(entry.workspace_id || entry.session).trim() || "hc";
  if (entry.state === "live") {
    const fg = resolveTerminalForeground(entry);
    if (fg) entry.foreground = fg;
  }
  const agent = inferHcAgent(entry);
  const cwd = optionalString(entry.cwd) || null;
  const title = optionalString(entry.title) || null;
  const name = optionalString(entry.name) || title || id;
  const rawSeq = entry.turn ?? entry.revision ?? entry.state_change_seq ?? 0;
  const revision = Number.isSafeInteger(Number(rawSeq)) ? Number(rawSeq) : 0;

  let agentSession: ObjectValue | null = null;
  if (
    entry.agent_session &&
    typeof entry.agent_session === "object" &&
    !Array.isArray(entry.agent_session)
  ) {
    agentSession = object(entry.agent_session);
  } else if (agent) {
    const labels =
      entry.labels && typeof entry.labels === "object" && !Array.isArray(entry.labels)
        ? object(entry.labels)
        : undefined;
    const sid = optionalString(
      labels?.kite_session_id ||
        entry.agent_session_id ||
        entry.thread_id ||
        entry.provider_session_id,
    ).trim();
    if (sid) {
      agentSession = {
        source: `kite:${agent}`,
        agent,
        kind: "id",
        value: sid,
      };
    }
  }

  const launchPending = Boolean(entry.launch_pending);
  const finished = optionalString(entry.state).trim().toLowerCase() === "finished";
  const interactiveReady =
    typeof entry.interactive_ready === "boolean"
      ? entry.interactive_ready
      : !launchPending && !finished;

  return {
    terminal_id: handle,
    pane_id: handle,
    tab_id: handle,
    workspace_id: workspaceId,
    name,
    title,
    agent,
    cwd,
    agent_status: normalizeHcStatus(
      entry.agent_status ?? entry.program_status ?? entry.status,
      entry.state,
    ),
    revision,
    state_change_seq: revision,
    launch_pending: launchPending,
    interactive_ready: interactiveReady,
    agent_session: agentSession,
    runtime: {
      backend: "herdr_core",
      handle: id,
      workspace_id: workspaceId,
    },
  };
}

function parseHcErrorDetail(stdout: Buffer, stderr: Buffer): { kind?: string; message: string } {
  for (const buf of [stderr, stdout]) {
    const raw = buf.toString("utf8").trim();
    if (!raw) continue;
    try {
      const parsed = object(JSON.parse(raw) as unknown);
      if (parsed.error && typeof parsed.error === "object" && !Array.isArray(parsed.error)) {
        const err = object(parsed.error);
        const kind = optionalString(err.kind);
        return {
          ...(kind ? { kind } : {}),
          message: optionalString(err.message) || raw,
        };
      }
    } catch {
      /* plain text error */
    }
    return { message: raw };
  }
  return { message: "" };
}

export async function probeHerdrCoreVersion(binary: string): Promise<string | undefined> {
  const { code, stdout } = await run([binary, "--version"], {
    timeout: 4000,
    allowFailure: true,
  });
  if (code !== 0) return undefined;
  const text = stdout.toString("utf8").trim();
  return text || undefined;
}

async function herdrCoreRequest(binary: string, request: ObjectValue): Promise<ObjectValue> {
  const id = request.id ?? "kite-backend";
  const method = string(request.method);
  const params =
    request.params && typeof request.params === "object" && !Array.isArray(request.params)
      ? object(request.params)
      : {};

  if (method === "agent.list") {
    const agents = (await hcInventory(binary))
      .map(normalizeHcTerminal)
      .filter((item): item is ObjectValue => item !== undefined);
    return { id, result: { type: "agent_list", agents } };
  }

  if (["agent.read", "agent.prompt", "agent.send_keys"].includes(method)) {
    const terminal = hcRawId(string(params.target));
    if (method.endsWith(".read")) {
      const read = await hcRequest(binary, "terminal.read", {
        terminal,
        lines: 120,
      });
      return { id, result: { read: { text: string(read.text) } } };
    }
    if (method === "agent.prompt") {
      const text = string(params.text);
      check(!text.includes("\0") && Buffer.byteLength(text) <= 65536, "invalid Core prompt");
      await hcRequest(binary, "terminal.send", { terminal, text, wait: false });
    } else {
      const keys = array(params.keys).map(string);
      check(
        keys.length > 0 &&
          keys.length <= 16 &&
          keys.every((k) => /^[A-Za-z0-9_+][A-Za-z0-9_+-]{0,31}$/.test(k)),
        "invalid Core keys",
      );
      await hcRequest(binary, "terminal.keys", { terminal, keys });
    }
    return { id, result: { type: "ok" } };
  }

  if (method === "pane.process_info") {
    const pane = string(params.pane_id);
    if (!isHerdrCoreHandle(pane)) {
      return {
        id,
        error: { code: "not_found", message: "herdr-core terminal not_found" },
      };
    }
    const rawId = hcRawId(pane);
    const { code, stdout, stderr } = await run([binary, "get", rawId, "--json"], {
      timeout: 5000,
      allowFailure: true,
    });
    if (code !== 0) {
      const detail = parseHcErrorDetail(stdout, stderr);
      const isNotFound =
        code === 3 || detail.kind === "not_found" || detail.message.includes("not_found");
      return {
        id,
        error: {
          code: isNotFound ? "not_found" : detail.kind || "hc_error",
          message:
            detail.message ||
            (isNotFound ? "Core terminal not_found" : "Core terminal inspection failed"),
        },
      };
    }
    const info = object(JSON.parse(stdout.toString("utf8") || "{}"));
    if (info.state === "finished") {
      return {
        id,
        error: { code: "not_found", message: `herdr-core terminal ${rawId} finished (not_found)` },
      };
    }
    const shellPid = Number(info.pid ?? info.shell_pid ?? 0);
    check(Number.isSafeInteger(shellPid) && shellPid > 1, "missing Core terminal PID");
    const fg = resolveTerminalForeground(info);
    const fgPid = fg
      ? Number(fg.pid ?? shellPid)
      : Number(info.foreground_process_group_id ?? shellPid);
    const fgProcs: Json[] = fg
      ? [
          {
            pid: fgPid,
            name: optionalString(fg.name),
            argv: Array.isArray(fg.argv) ? fg.argv : [],
          },
        ]
      : Array.isArray(info.foreground_processes)
        ? info.foreground_processes
        : [];
    const cwd = (fg ? optionalString(fg.cwd) : "") || optionalString(info.cwd);
    return {
      id,
      result: {
        process_info: {
          shell_pid: shellPid,
          kite_record: optionalString(object(info.labels ?? {}).kite_record),
          foreground_known: Boolean(fg || info.foreground_process_group_id),

          foreground_process_group_id: fgPid,
          foreground_processes: fgProcs,
          ...(cwd ? { cwd } : {}),
        },
      },
    };
  }

  if (method === "workspace.create") {
    const baseArgv = [binary, "run", "--bg", "--no-parent", "--json"];
    const cwd = optionalString(params.cwd).trim();
    const label = optionalString(params.label).trim();
    if (cwd) {
      check(!hasControlChar(cwd), "invalid workspace cwd");
      baseArgv.push("--cwd", cwd);
    }
    const owner = optionalString(params.kite_record);
    if (owner) {
      check(/^[a-f0-9]{32,64}$/.test(owner), "invalid Kite terminal owner");
      baseArgv.push("--label", `kite_record=${owner}`, "--rm");
    }
    const namedArgv = [...baseArgv];
    if (label) {
      check(!hasControlChar(label), "invalid workspace label");
      namedArgv.push("--name", normalizeHcName(label));
    }
    if (owner) {
      // A private POSIX shell gives agent.start a known quoting and exit contract.
      for (const argv of [baseArgv, namedArgv]) argv.push("--", "/bin/sh");
    }
    let result = await run(namedArgv, { timeout: 8000, allowFailure: true });
    if (result.code !== 0 && label) {
      const detail = parseHcErrorDetail(result.stdout, result.stderr);
      if (detail.kind === "name_taken") {
        // Real `hc run --name` rejects collisions among live terminals; retry unnamed cleanly.
        result = await run(baseArgv, { timeout: 8000, allowFailure: true });
      }
    }
    if (result.code !== 0) {
      const detail = parseHcErrorDetail(result.stdout, result.stderr);
      return {
        id,
        error: {
          code: detail.kind || "hc_error",
          message: detail.message || `hc run exited ${result.code}`,
        },
      };
    }
    const created = object(JSON.parse(result.stdout.toString("utf8") || "{}"));
    const rawId = string(
      created.address || created.id || created.terminal_id || created.session_id,
    ).trim();
    const cleanId = rawId.startsWith("hc:") ? rawId.slice("hc:".length) : rawId;
    check(HC_ID.test(cleanId), "invalid herdr-core created terminal id");
    const handle = `hc:${cleanId}`;
    const workspaceId = optionalString(created.workspace_id || created.session).trim() || "hc";
    return {
      id,
      result: {
        workspace: { workspace_id: workspaceId },
        root_pane: { pane_id: handle, terminal_id: handle },
      },
    };
  }

  if (method === "agent.start") {
    const pane = string(params.pane_id);
    const rawId = hcRawId(pane);
    const kind = string(params.kind);
    check(kind === "codex" || kind === "claude", "unsupported herdr-core agent kind");
    const args = array(params.args ?? []).map(string);
    const owner = optionalString(params.kite_record);
    if (owner) {
      let info = await hcRequest(binary, "terminal.get", { terminal: rawId });
      let resolvedFg = resolveTerminalForeground(info);
      for (let retry = 0; !resolvedFg && retry < 20; retry++) {
        await Bun.sleep(retry < 4 ? 25 : 100);
        info = await hcRequest(binary, "terminal.get", { terminal: rawId });
        resolvedFg = resolveTerminalForeground(info);
      }
      const fg = resolvedFg ?? {};
      check(
        object(info.labels ?? {}).kite_record === owner &&
          info.state === "live" &&
          info.pid === fg.pid &&
          Array.isArray(info.argv) &&
          info.argv[0] === "/bin/sh",
        "Core terminal ownership or foreground changed",
      );
    }
    // A long-lived Core server can have a different PATH from Kite Node.
    // Resolve only the allowlisted provider on the host, never a caller-supplied path.
    const executable = owner ? Bun.which(kind, { PATH: process.env.PATH ?? "" }) : kind;
    check(
      executable && (!owner || (isAbsolute(executable) && !hasControlChar(executable))),
      "provider executable unavailable",
    );
    const line = [executable, ...args].map(shellQuote).join(" ") + (owner ? "; exit" : "");
    // Real `hc send --json <t> -- <text>` pastes text and presses Enter; `--` shields leading `-`.
    const sent = await run([binary, "send", "--json", rawId, "--", line], {
      timeout: 8000,
      allowFailure: true,
    });
    if (sent.code !== 0) {
      const detail = parseHcErrorDetail(sent.stdout, sent.stderr);
      return {
        id,
        error: {
          code: detail.kind || "hc_error",
          message: detail.message || `hc send exited ${sent.code}`,
        },
      };
    }
    return {
      id,
      result: {
        type: "agent_started",
        agent: {
          terminal_id: pane,
          pane_id: pane,
          tab_id: pane,
          workspace_id: "hc",
          name: optionalString(params.name) || rawId,
          title: null,
          agent: kind,
          cwd: null,
          agent_status: "working",
          revision: 1,
          state_change_seq: 1,
          launch_pending: true,
          interactive_ready: true,
          agent_session: null,
          runtime: {
            backend: "herdr_core",
            handle: rawId,
            workspace_id: "hc",
          },
        },
      },
    };
  }

  return {
    id,
    error: {
      code: "unsupported_method",
      message: `herdr-core does not implement ${method}`,
    },
  };
}

export interface DirectCoreCodexLaunch {
  cwd?: string | null | undefined;
  label?: string | undefined;
  kiteRecord: string;
  thread: string;
  socket: string;
}

export interface DirectCoreCodexResult {
  pane: string;
  rawId: string;
  workspaceId: string;
  pid?: number | undefined;
}

/**
 * Launch foreground `codex --remote` directly in Herdr Core with labels attached atomically,
 * bypassing the intermediate `/bin/sh` + `hc send` quiet pause and foreground-scan wait.
 */
export async function launchCoreCodexTerminal(
  binary: string,
  options: DirectCoreCodexLaunch,
): Promise<DirectCoreCodexResult> {
  check(detectTerminalBackend(binary) === "herdr_core", "Herdr Core backend unavailable");
  check(/^[a-f0-9]{32,64}$/.test(options.kiteRecord), "invalid Kite terminal owner");
  check(UUID.test(options.thread), "invalid Codex thread ID");
  check(
    options.socket.length > 0 && !hasControlChar(options.socket),
    "invalid Codex backend socket",
  );
  // Resolve only the allowlisted provider from Kite Node's PATH, matching agent.start.
  const executable = Bun.which("codex", { PATH: process.env.PATH ?? "" });
  check(
    executable && isAbsolute(executable) && !hasControlChar(executable),
    "provider executable unavailable",
  );
  const codexArgv = [
    executable,
    "--remote",
    `unix://${options.socket}`,
    "-c",
    "check_for_update_on_startup=false",
    "resume",
    options.thread,
  ];
  const baseArgv = [binary, "run", "--bg", "--no-parent", "--json"];
  const cwd = (options.cwd ?? "").trim();
  if (cwd) {
    check(!hasControlChar(cwd), "invalid workspace cwd");
    baseArgv.push("--cwd", cwd);
  }
  baseArgv.push(
    "--label",
    `kite_record=${options.kiteRecord}`,
    "--label",
    "kite_agent=codex",
    "--label",
    `kite_session_id=${options.thread}`,
    "--rm",
  );
  const label = (options.label ?? "").trim();
  const namedArgv = [...baseArgv];
  if (label) {
    check(!hasControlChar(label), "invalid workspace label");
    namedArgv.push("--name", normalizeHcName(label));
  }
  baseArgv.push("--", ...codexArgv);
  namedArgv.push("--", ...codexArgv);
  let result = await run(namedArgv, { timeout: 8000, allowFailure: true });
  if (result.code !== 0 && label) {
    const detail = parseHcErrorDetail(result.stdout, result.stderr);
    if (detail.kind === "name_taken") {
      result = await run(baseArgv, { timeout: 8000, allowFailure: true });
    }
  }
  if (result.code !== 0) {
    const detail = parseHcErrorDetail(result.stdout, result.stderr);
    throw new Error(detail.message || `hc run exited ${result.code}`);
  }
  const created = object(JSON.parse(result.stdout.toString("utf8") || "{}"));
  const rawId = string(
    created.address || created.id || created.terminal_id || created.session_id,
  ).trim();
  const cleanId = rawId.startsWith("hc:") ? rawId.slice("hc:".length) : rawId;
  check(HC_ID.test(cleanId), "invalid herdr-core created terminal id");
  const workspaceId = optionalString(created.workspace_id || created.session).trim() || "hc";
  const createdPid = Number(created.pid ?? created.shell_pid ?? 0);
  return {
    pane: `hc:${cleanId}`,
    rawId: cleanId,
    workspaceId,
    ...(Number.isSafeInteger(createdPid) && createdPid > 1 ? { pid: createdPid } : {}),
  };
}

export async function killCoreTerminal(binary: string, rawId: string): Promise<void> {
  if (detectTerminalBackend(binary) !== "herdr_core" || !HC_ID.test(rawId)) return;
  await run([binary, "kill", rawId], { timeout: 5000, allowFailure: true }).catch(() => {});
}

export async function rawTerminalRequest(
  binary: string,
  request: ObjectValue,
): Promise<ObjectValue> {
  const kind = detectTerminalBackend(binary);
  const id: Json = request.id ?? "kite-backend";
  if (kind === "none") {
    if (request.method === "agent.list") return { id, result: { agents: [] } };
    if (request.method === "pane.process_info") {
      return {
        id,
        error: { code: "not_found", message: "terminal backend unavailable (none)" },
      };
    }
    return {
      id,
      error: { code: "unavailable", message: "terminal backend disabled (none)" },
    };
  }
  return herdrCoreRequest(binary, request);
}
