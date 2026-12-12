import { existsSync, readFileSync } from "node:fs";
import { basename, isAbsolute, join } from "node:path";
import { type ObjectValue, RUNTIME_DEFAULTS } from "@kite/protocol";
import { home } from "@kite/runtime";
import { optionalObject } from "@kite/runtime/socket";

/**
 * Shared global system instructions injected by Kite into every managed model
 * service so Kite-owned capabilities stay consistent across all providers
 * without modifying user config files or overwriting user/project rules.
 */
const SUBTASK_DEFAULT_DESC = [
  RUNTIME_DEFAULTS.subtask.provider,
  RUNTIME_DEFAULTS.subtask.model,
  RUNTIME_DEFAULTS.subtask.effort,
]
  .filter(Boolean)
  .join("/");
const CODEX_DEFAULT_DESC = [
  RUNTIME_DEFAULTS.providers.codex?.model,
  RUNTIME_DEFAULTS.providers.codex?.effort,
]
  .filter(Boolean)
  .join("/");

const MAX_INDEX_ENTRIES = 20;
const MAX_INDEX_BYTES = 3072;

export const KITE_SHARED_MEMORY_PROMPT = [
  "- Shared memory (`knowledge` MCP when available): Consult `list_index` or `search` before exploring recurring project conventions/pitfalls, and `read` before relying on or editing an entry.",
  "- Shared memory write rules: Persist only durable, verified conclusions classified as `decision`, `pitfall`, `convention`, `environment`, `reference`, or time-bounded `project_state`, with a concrete `trigger`, concise `summary`, and verifiable `sources` (repo-relative path, portable `~/...`, commit, URL, or command/artifact evidence — never temp or `/Users/`/`/home/` paths) plus repo-relative `code_refs` when tied to code.",
  "- Shared memory exclusions: Never record facts derivable from current source files or git history, raw debugging transcripts, unverified guesses, or placeholder sources such as `conversation` / `user`.",
  "- Shared memory hygiene: Before creating a new entry, check `list_index` / `search`; prefer `read` + updating with `expected_revision`, or `supersedes` / `deprecate` over creating duplicate or conflicting entries.",
].join("\n");

export const KITE_SYSTEM_PROMPT = [
  "You are running inside a Kite-managed session on this host.",
  `- Subtasks and delegation: Use Kite session control v2 (\`kite acp\` or \`kite_session_*\`) for all requested subtasks. Do not launch harness-local subagents. Kite binds the parent via \`KITE_SESSION_ID\` / \`CODEX_THREAD_ID\`. Subtasks default to \`${SUBTASK_DEFAULT_DESC}\` when omitted; \`codex\` defaults to \`${CODEX_DEFAULT_DESC}\`.`,
  "- Child requests go only to the immediate parent. Monitor wait/status and resolve questions with `kite_session_answer` and manual reviews with `kite_session_decide` within your authority. If unsure or missing authorization, ask in your own session first, then relay the result to the child. Only the root asks the user.",
  "- Host and desktop operations: Use Kite (`kite docs`, `kite status`, `kite sessions`, `kite desktop`, or the `kite_*` MCP tools) for host queries and configured Linux X11 desktop control.",
  KITE_SHARED_MEMORY_PROMPT,
  "- Clarifying questions: When asking your parent or the root user to clarify requirements, prefer the provider's structured user-question tool over plain-text option lists when available.",
  "- Read `kite docs collaboration` or `kite docs desktop` on demand when detailed Kite CLI/MCP usage is needed.",
].join("\n");

export interface AcpMcpServer {
  name: string;
  command: string;
  args: string[];
  env: { name: string; value: string }[];
}

export interface KitePromptOptions {
  cwd?: string | undefined;
  env?: NodeJS.ProcessEnv | undefined;
  homeDir?: string | undefined;
  exists?: ((path: string) => boolean) | undefined;
  readText?: ((path: string) => string | null) | undefined;
}

interface CachedKnowledgeEntry {
  id?: unknown;
  project?: unknown;
  kind?: unknown;
  status?: unknown;
  title?: unknown;
  trigger?: unknown;
  summary?: unknown;
  updated_at?: unknown;
}

interface CachedKnowledgeIndex {
  version?: unknown;
  entries?: unknown;
}

export function kiteCliPath(
  env: NodeJS.ProcessEnv = process.env,
  which: (command: string) => string | null = (command) =>
    Bun.which(command, { PATH: env.PATH ?? "" }),
  exists: (path: string) => boolean = existsSync,
  homeDir: string = home(),
): string | null {
  const override = env.KITE_CLI_PATH?.trim();
  if (override) return isAbsolute(override) && exists(override) ? override : null;
  const local = join(homeDir, ".local/bin/kite");
  if (exists(local)) return local;
  return which("kite");
}

export function kiteSetupPath(
  env: NodeJS.ProcessEnv = process.env,
  which: (command: string) => string | null = (command) =>
    Bun.which(command, { PATH: env.PATH ?? "" }),
  exists: (path: string) => boolean = existsSync,
  homeDir: string = home(),
): string | null {
  const override = env.KITE_SETUP_PATH?.trim();
  if (override) return isAbsolute(override) && exists(override) ? override : null;
  const local = join(homeDir, ".local/bin/kite-setup");
  if (exists(local)) return local;
  return which("kite-setup");
}

export function knowledgeConfigured(
  env: NodeJS.ProcessEnv = process.env,
  exists: (path: string) => boolean = existsSync,
  homeDir: string = home(),
): boolean {
  if (env.OUTLINE_URL?.trim() && env.OUTLINE_API_KEY?.trim()) return true;
  return exists(join(homeDir, ".config/kite/outline.json"));
}

/**
 * Session-scoped Kite MCP servers injected into ACP sessions and Codex
 * app-server launches. Forwards `KITE_SESSION_ID` explicitly so child MCP
 * servers retain parent-session binding even when a provider filters env vars,
 * and injects `knowledge` when Outline shared memory is configured on this host.
 */
export function kiteMcpServers(
  env: NodeJS.ProcessEnv = process.env,
  which?: (command: string) => string | null,
  exists?: (path: string) => boolean,
  homeDir?: string,
): AcpMcpServer[] {
  if (env.KITE_DISABLE_MCP_INJECTION === "1") return [];
  const servers: AcpMcpServer[] = [];
  const command = kiteCliPath(env, which, exists, homeDir);
  if (command) {
    const forwarded = env.KITE_SESSION_ID
      ? [{ name: "KITE_SESSION_ID", value: env.KITE_SESSION_ID }]
      : [];
    servers.push(
      { name: "kite", command, args: ["mcp"], env: forwarded },
      { name: "kite_acp", command, args: ["acp", "mcp"], env: forwarded },
    );
  }
  if (env.KITE_DISABLE_KNOWLEDGE_MCP !== "1" && knowledgeConfigured(env, exists, homeDir)) {
    const setupCmd = kiteSetupPath(env, which, exists, homeDir);
    if (setupCmd) {
      const outlineEnv: { name: string; value: string }[] = [];
      if (env.OUTLINE_URL?.trim()) {
        outlineEnv.push({ name: "OUTLINE_URL", value: env.OUTLINE_URL.trim() });
      }
      if (env.OUTLINE_API_KEY?.trim()) {
        outlineEnv.push({ name: "OUTLINE_API_KEY", value: env.OUTLINE_API_KEY.trim() });
      }
      servers.push({
        name: "knowledge",
        command: setupCmd,
        args: ["outline", "mcp"],
        env: outlineEnv,
      });
    }
  }
  return servers;
}

function defaultReadText(path: string): string | null {
  try {
    return readFileSync(path, "utf8");
  } catch {
    return null;
  }
}

/**
 * Renders a compact, zero-network project memory index from the local
 * `~/.cache/kite/knowledge-index.json` cache (capped to 20 entries / 3072 bytes).
 * Fails open returning `null` when the cache is absent, unreadable, or empty.
 */
export function renderProjectMemoryIndex(options?: KitePromptOptions): string | null {
  const cwd = options?.cwd?.trim();
  if (!cwd) return null;
  const env = options?.env ?? process.env;
  if (env.KITE_DISABLE_KNOWLEDGE_MCP === "1") return null;
  const homeDir = options?.homeDir ?? home();
  const cachePath =
    env.KITE_KNOWLEDGE_INDEX_PATH?.trim() || join(homeDir, ".cache/kite/knowledge-index.json");
  const readText = options?.readText ?? defaultReadText;
  const raw = readText(cachePath);
  if (!raw) return null;

  let parsed: CachedKnowledgeIndex;
  try {
    parsed = JSON.parse(raw) as CachedKnowledgeIndex;
  } catch {
    return null;
  }
  if (parsed.version !== 2 || !Array.isArray(parsed.entries)) return null;

  const projectName = basename(cwd.replace(/[/\\]+$/, "")).toLowerCase();
  if (!projectName) return null;

  const GLOBAL_KINDS = new Set(["convention", "decision", "environment"]);
  const projectEntries: CachedKnowledgeEntry[] = [];
  const globalEntries: CachedKnowledgeEntry[] = [];

  for (const item of parsed.entries as CachedKnowledgeEntry[]) {
    if (!item || typeof item !== "object") continue;
    const id = typeof item.id === "string" ? item.id.trim() : "";
    const status = typeof item.status === "string" ? item.status.trim().toLowerCase() : "";
    const project = typeof item.project === "string" ? item.project.trim().toLowerCase() : "";
    if (!id || id.startsWith("index-") || status !== "verified") continue;
    if (project === projectName) {
      projectEntries.push(item);
    } else if (project === "global") {
      const kind = typeof item.kind === "string" ? item.kind.trim().toLowerCase() : "";
      if (GLOBAL_KINDS.has(kind)) {
        globalEntries.push(item);
      }
    }
  }

  const byUpdatedDesc = (a: CachedKnowledgeEntry, b: CachedKnowledgeEntry): number => {
    const au = typeof a.updated_at === "string" ? a.updated_at : "";
    const bu = typeof b.updated_at === "string" ? b.updated_at : "";
    return bu.localeCompare(au);
  };
  projectEntries.sort(byUpdatedDesc);
  globalEntries.sort(byUpdatedDesc);

  const combined = [...projectEntries, ...globalEntries];
  if (combined.length === 0) return null;

  const header = "<kite-shared-memory-index>";
  const footer = "</kite-shared-memory-index>";
  const lines: string[] = [header];
  let byteCount = Buffer.byteLength(`${header}\n${footer}`, "utf8");

  for (const item of combined) {
    if (lines.length - 1 >= MAX_INDEX_ENTRIES) break;
    const id = String(item.id).trim();
    const kind = typeof item.kind === "string" && item.kind.trim() ? item.kind.trim() : "legacy";
    const project =
      typeof item.project === "string" && item.project.trim() ? item.project.trim() : "global";
    const trigger =
      typeof item.trigger === "string" && item.trigger.trim()
        ? item.trigger.trim()
        : typeof item.title === "string"
          ? item.title.trim()
          : id;
    const summary =
      typeof item.summary === "string" && item.summary.trim() ? item.summary.trim() : "";
    const line = summary
      ? `- [${id}] (${kind} | ${project}) ${trigger} — ${summary}`
      : `- [${id}] (${kind} | ${project}) ${trigger}`;
    const lineBytes = Buffer.byteLength(`${line}\n`, "utf8");
    if (byteCount + lineBytes > MAX_INDEX_BYTES) break;
    lines.push(line);
    byteCount += lineBytes;
  }

  if (lines.length <= 1) return null;
  lines.push(footer);
  return lines.join("\n");
}

export function kiteSystemPrompt(options?: KitePromptOptions): string {
  const indexBlock = renderProjectMemoryIndex(options);
  if (!indexBlock) return KITE_SYSTEM_PROMPT;
  return `${KITE_SYSTEM_PROMPT}\n\n${indexBlock}`;
}

export function antigravitySystemPromptAppendSupported(capabilities: ObjectValue): boolean {
  const ag = optionalObject(optionalObject(capabilities._meta).antigravity);
  return optionalObject(ag.systemPrompt).append === true;
}

export function antigravitySessionMeta(
  supportsAppend: boolean,
  options?: KitePromptOptions,
): ObjectValue | undefined {
  if (!supportsAppend) return undefined;
  return {
    antigravity: {
      systemPrompt: {
        append: kiteSystemPrompt(options),
      },
    },
  };
}

export function acpSystemPromptMeta(
  capabilities: ObjectValue,
  options?: KitePromptOptions,
): ObjectValue | undefined {
  const meta = optionalObject(capabilities._meta);
  const sp = optionalObject(meta.systemPrompt);
  if (sp.append !== true && meta.systemPrompt !== true) return undefined;
  return {
    systemPrompt: {
      mode: "append",
      content: [{ type: "text", text: kiteSystemPrompt(options) }],
    },
  };
}

/**
 * Codex `-c key=value` overrides injected into Kite-owned `codex app-server`
 * processes. Uses TOML basic strings so nested `[mcp_servers.*]` tables merge
 * with existing user config without modifying `~/.codex/config.toml`.
 */
export function codexConfigOverrides(
  env: NodeJS.ProcessEnv = process.env,
  which?: (command: string) => string | null,
  exists?: (path: string) => boolean,
  homeDir?: string,
  cwd?: string,
): string[] {
  const codex = RUNTIME_DEFAULTS.providers.codex;
  const args: string[] = [];
  if (codex) {
    args.push("-c", `model=${JSON.stringify(codex.model)}`);
    if (codex.effort) args.push("-c", `model_reasoning_effort=${JSON.stringify(codex.effort)}`);
  }
  const prompt = cwd ? kiteSystemPrompt({ cwd, env, homeDir, exists }) : KITE_SYSTEM_PROMPT;
  args.push("-c", `developer_instructions=${JSON.stringify(prompt)}`);
  for (const server of kiteMcpServers(env, which, exists, homeDir)) {
    args.push("-c", `mcp_servers.${server.name}.command=${JSON.stringify(server.command)}`);
    args.push("-c", `mcp_servers.${server.name}.args=${JSON.stringify(server.args)}`);
    for (const pair of server.env) {
      if (pair.name === "KITE_SESSION_ID") continue;
      args.push("-c", `mcp_servers.${server.name}.env.${pair.name}=${JSON.stringify(pair.value)}`);
    }
  }
  return args;
}
