import { basename } from "node:path";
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

export type TerminalBackendKind = "herdr_tui" | "herdr_core" | "none";
export type RuntimeBackendKind = "herdr_tui" | "herdr_core" | "kite_harness" | "direct";

export interface RuntimeAttachment {
  backend: RuntimeBackendKind;
  handle: string;
  workspace_id?: string;
  owner_id?: string;
}

const HERDR_TUI_PANE = /^[A-Za-z0-9_-]+:p\d+$/;
const HERDR_CORE_HANDLE = /^hc:[A-Za-z0-9_-]{1,64}$/;
const DIRECT_CODEX_HANDLE = /^codex:[0-9a-fA-F-]{36}$/;
const HC_ID = /^[A-Za-z0-9_-]{1,64}$/;
const RUNTIME_BACKENDS = new Set<RuntimeBackendKind>([
  "herdr_tui",
  "herdr_core",
  "kite_harness",
  "direct",
]);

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
  if (basename(trimmed) === "hc") return "herdr_core";
  return "herdr_tui";
}

export function isHerdrTuiPane(handle: string | null | undefined): boolean {
  return typeof handle === "string" && HERDR_TUI_PANE.test(handle);
}

export function isHerdrCoreHandle(handle: string | null | undefined): boolean {
  return typeof handle === "string" && HERDR_CORE_HANDLE.test(handle);
}

export function isDirectCodexHandle(handle: string | null | undefined): boolean {
  return (
    typeof handle === "string" &&
    DIRECT_CODEX_HANDLE.test(handle) &&
    UUID.test(handle.slice("codex:".length))
  );
}

/** Accept legacy Herdr TUI panes (`w1:p1`), herdr-core handles (`hc:t1`), and direct Codex owners (`codex:<uuid>`). */
export function isValidOwnerHandle(handle: string | null | undefined): boolean {
  return isHerdrTuiPane(handle) || isHerdrCoreHandle(handle) || isDirectCodexHandle(handle);
}

export function hcRawId(handle: string): string {
  check(isHerdrCoreHandle(handle), "invalid herdr-core terminal handle");
  return handle.slice("hc:".length);
}

export function normalizeRuntimeAttachment(value: unknown): RuntimeAttachment | undefined {
  if (value === undefined || value === null) return undefined;
  const row = object(value);
  const backend = string(row.backend) as RuntimeBackendKind;
  check(RUNTIME_BACKENDS.has(backend), "invalid runtime backend");
  const handle = string(row.handle).trim();
  check(
    handle.length > 0 && handle.length <= 256 && !hasControlChar(handle),
    "invalid runtime handle",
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
  binary: string,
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
  const kind = detectTerminalBackend(binary);
  if (kind === "herdr_tui") {
    return {
      backend: "herdr_tui",
      handle,
      ...(workspaceId ? { workspace_id: workspaceId } : {}),
      ...(ownerId ? { owner_id: ownerId } : {}),
    };
  }
  return undefined;
}

function shellQuote(arg: string): string {
  check(!arg.includes("\0"), "invalid command argument");
  return `'${arg.replace(/'/g, "'\\''")}'`;
}

function normalizeHcStatus(raw: unknown): string {
  const s = optionalString(raw).trim().toLowerCase();
  if (["working", "running", "busy", "active"].includes(s)) return "working";
  if (["blocked", "waiting", "waiting_approval", "needs_attention"].includes(s)) return "blocked";
  if (["done", "completed", "exited"].includes(s)) return "done";
  if (["failed", "error", "crashed"].includes(s)) return "failed";
  return "idle";
}

function inferHcAgent(entry: ObjectValue): string | null {
  const explicit = optionalString(entry.agent || entry.kind)
    .trim()
    .toLowerCase();
  if (explicit === "codex" || explicit === "claude") return explicit;
  const program = optionalString(entry.program || entry.command || entry.name).toLowerCase();
  if (program.includes("codex")) return "codex";
  if (program.includes("claude")) return "claude";
  return null;
}

function parseHcListPayload(raw: unknown): ObjectValue[] {
  if (Array.isArray(raw)) return raw.map(object);
  const obj = object(raw);
  if (Array.isArray(obj.terminals)) return obj.terminals.map(object);
  if (Array.isArray(obj.sessions)) return obj.sessions.map(object);
  if (Array.isArray(obj.agents)) return obj.agents.map(object);
  return [];
}

function normalizeHcTerminal(entry: ObjectValue): ObjectValue | undefined {
  const rawId = optionalString(entry.id || entry.terminal_id || entry.session_id).trim();
  const id = rawId.startsWith("hc:") ? rawId.slice("hc:".length) : rawId;
  if (!HC_ID.test(id)) return undefined;
  const handle = `hc:${id}`;
  const workspaceId = optionalString(entry.workspace_id).trim() || "hc";
  const agent = inferHcAgent(entry);
  const cwd = optionalString(entry.cwd) || null;
  const title = optionalString(entry.title) || null;
  const name = optionalString(entry.name) || title || id;
  const revision = Number.isSafeInteger(Number(entry.revision ?? entry.state_change_seq ?? 0))
    ? Number(entry.revision ?? entry.state_change_seq ?? 0)
    : 0;

  let agentSession: ObjectValue | null = null;
  if (
    entry.agent_session &&
    typeof entry.agent_session === "object" &&
    !Array.isArray(entry.agent_session)
  ) {
    agentSession = object(entry.agent_session);
  } else if (agent) {
    const sid = optionalString(
      entry.agent_session_id || entry.thread_id || entry.provider_session_id,
    ).trim();
    if (sid) {
      agentSession = {
        source: `hc:${agent}`,
        agent,
        kind: "id",
        value: sid,
      };
    }
  }

  return {
    terminal_id: handle,
    pane_id: handle,
    tab_id: handle,
    workspace_id: workspaceId,
    name,
    title,
    agent,
    cwd,
    agent_status: normalizeHcStatus(entry.agent_status ?? entry.status ?? entry.state),
    revision,
    state_change_seq: revision,
    launch_pending: Boolean(entry.launch_pending),
    interactive_ready: entry.interactive_ready !== false,
    agent_session: agentSession,
    runtime: {
      backend: "herdr_core",
      handle: id,
      workspace_id: workspaceId,
    },
  };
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
    const { code, stdout, stderr } = await run([binary, "list", "--json"], {
      timeout: 8000,
      allowFailure: true,
    });
    if (code !== 0) {
      return {
        id,
        error: {
          code: "hc_error",
          message: stderr.toString("utf8").trim() || `hc list exited ${code}`,
        },
      };
    }
    const entries = parseHcListPayload(JSON.parse(stdout.toString("utf8") || "[]"));
    const agents = entries
      .map(normalizeHcTerminal)
      .filter((item): item is ObjectValue => item !== undefined);
    return { id, result: { agents } };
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
    const { code, stdout, stderr } = await run([binary, "read", rawId, "--json"], {
      timeout: 5000,
      allowFailure: true,
    });
    if (code !== 0) {
      const detail = stderr.toString("utf8").trim();
      return {
        id,
        error: {
          code: "not_found",
          message: detail || `herdr-core terminal ${rawId} not_found`,
        },
      };
    }
    const info = object(JSON.parse(stdout.toString("utf8") || "{}"));
    const shellPid = Number(info.shell_pid ?? info.pid ?? 0);
    const fgPgid = Number(info.foreground_process_group_id ?? info.fg_pgid ?? shellPid);
    const fgProcs = Array.isArray(info.foreground_processes) ? info.foreground_processes : [];
    return {
      id,
      result: {
        process_info: {
          shell_pid: shellPid,
          foreground_process_group_id: fgPgid,
          foreground_processes: fgProcs,
          ...(typeof info.cwd === "string" && info.cwd ? { cwd: info.cwd } : {}),
        },
      },
    };
  }

  if (method === "workspace.create") {
    const argv = [binary, "create", "--json"];
    const cwd = optionalString(params.cwd).trim();
    const label = optionalString(params.label).trim();
    if (cwd) {
      check(!hasControlChar(cwd), "invalid workspace cwd");
      argv.push("--cwd", cwd);
    }
    if (label) {
      check(!hasControlChar(label), "invalid workspace label");
      argv.push("--name", label);
    }
    const { code, stdout, stderr } = await run(argv, { timeout: 8000, allowFailure: true });
    if (code !== 0) {
      return {
        id,
        error: {
          code: "hc_error",
          message: stderr.toString("utf8").trim() || `hc create exited ${code}`,
        },
      };
    }
    const created = object(JSON.parse(stdout.toString("utf8") || "{}"));
    const rawId = string(created.id || created.terminal_id || created.session_id).trim();
    const cleanId = rawId.startsWith("hc:") ? rawId.slice("hc:".length) : rawId;
    check(HC_ID.test(cleanId), "invalid herdr-core created terminal id");
    const handle = `hc:${cleanId}`;
    const workspaceId = optionalString(created.workspace_id).trim() || "hc";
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
    const line = [kind, ...args].map(shellQuote).join(" ");
    const sent = await run([binary, "send", rawId, line], { timeout: 8000, allowFailure: true });
    if (sent.code !== 0) {
      return {
        id,
        error: {
          code: "hc_error",
          message: sent.stderr.toString("utf8").trim() || `hc send exited ${sent.code}`,
        },
      };
    }
    const enter = await run([binary, "keys", rawId, "Enter"], {
      timeout: 5000,
      allowFailure: true,
    });
    if (enter.code !== 0) {
      return {
        id,
        error: {
          code: "hc_error",
          message: enter.stderr.toString("utf8").trim() || `hc keys exited ${enter.code}`,
        },
      };
    }
    return {
      id,
      result: {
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

  if (method === "pane.report_agent_session") {
    return { id, result: { type: "ok" } };
  }

  return {
    id,
    error: {
      code: "unsupported_method",
      message: `herdr-core does not implement ${method}`,
    },
  };
}

/** Low-level terminal bridge transport supporting Herdr TUI, herdr-core (`hc`), and Herdr-free (`none`). */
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
  if (kind === "herdr_core") {
    return herdrCoreRequest(binary, request);
  }
  return object(
    JSON.parse(
      (
        await run([binary, "remote-api-bridge"], {
          input: `${JSON.stringify(request)}\n`,
          timeout: 15000,
        })
      ).stdout.toString(),
    ) as unknown,
  );
}
