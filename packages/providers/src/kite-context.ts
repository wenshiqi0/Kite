import { existsSync, readFileSync, type StatsFs, statfsSync } from "node:fs";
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
const LOW_DISK_GIB = 20;

export const KITE_SHARED_MEMORY_PROMPT = [
  "- If `knowledge` MCP is available, use `list_index` or `search` before investigating recurring project conventions or pitfalls and before creating entries. `read` before relying on or editing an entry.",
  "- Save only durable, verified conclusions as `decision`, `pitfall`, `convention`, `environment`, `reference` or time-bounded `project_state`. Prefer updates with `expected_revision`, `supersedes` or `deprecate` to duplicates.",
  "- Give a concrete `trigger`, brief `summary`, verifiable `sources` (repo-relative path, `~/...`, commit, URL, command or artifact) and repo-relative `code_refs` for code. Exclude temporary paths, `/Users/`, `/home/` and placeholders like `conversation` or `user`.",
  "- Never record facts derivable from source or git history, raw debug logs or guesses.",
].join("\n");

export const KITE_SYSTEM_PROMPT = [
  "You are in a Kite-managed session.",
  "- On the first substantive turn when `kite_session_title` is available, always call it once with a short, specific title in the user's language before finishing (even for Q&A or planning turns). Keep this metadata out of your reply.",
  "- Describe the purpose of each action briefly in the user's language in supported activity fields (Bash description, toolSummary). In functions.exec JavaScript, add a leading `// Purpose: …` line after any @exec directive.",
  "- Use `kite status`, `kite sessions`, `kite desktop` or `kite_*` MCP for host queries and Linux X11 control. Consult `kite docs desktop` or `kite docs collaboration` as needed.",
  `- Delegate requested work only via Kite v2 (\`kite acp\` or \`kite_session_*\`). Never launch harness-local subagents. Defaults are \`${SUBTASK_DEFAULT_DESC}\` for subtasks and \`${CODEX_DEFAULT_DESC}\` for Codex.`,
  "- For delegated steps of the current task, spawn child sessions and summarize their results here. Kite binds the parent via `KITE_SESSION_ID` or `CODEX_THREAD_ID`.",
  "- If you find an unrelated issue, briefly describe it and its impact. Ask whether to investigate in a separate top-level session. Do not pursue it here or as a child.",
  "- Spawn with `standalone: true` (CLI `--standalone`) only after user approval. If the user explicitly requests an independent session, start it directly.",
  "- Inspect or recover cross-machine sessions via `kite_session_list` / `kite_session_status` / `kite_session_read` (pass `recentTurns` for multi-turn context); do not fall back to SSH to read remote session catalogs or transcripts.",
  "- Monitor child wait/status. Only the immediate parent answers (`kite_session_answer`) or reviews (`kite_session_decide`). If unsure or unauthorized, ask in your own session first and relay the decision.",
  "- Only the root asks the user. Prefer the provider's structured user-question tool for clarifications and standalone proposals.",
  KITE_SHARED_MEMORY_PROMPT,
].join("\n");

export interface AcpMcpServer {
  name: string;
  command: string;
  args: string[];
  env: { name: string; value: string }[];
}

/** A freshly launched owner replaces the caller's binding with its own. */
export function clearCallerBinding(env: NodeJS.ProcessEnv): void {
  delete env.KITE_SESSION_ID;
  delete env.CODEX_THREAD_ID;
  delete env.KITE_CODEX_MCP_SOCKET;
}

export interface KitePromptOptions {
  cwd?: string | undefined;
  env?: NodeJS.ProcessEnv | undefined;
  homeDir?: string | undefined;
  exists?: ((path: string) => boolean) | undefined;
  readText?: ((path: string) => string | null) | undefined;
  statfs?: ((path: string) => Pick<StatsFs, "blocks" | "bsize" | "bavail">) | undefined;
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
  const fromPath = which("kite");
  if (fromPath) return fromPath;
  const localNode = join(homeDir, ".local/bin/kite-node");
  if (exists(localNode)) return localNode;
  return which("kite-node");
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

function defaultCustomizationsDisabled(command: readonly string[] | undefined): boolean {
  if (!command) return false;
  let disabled = false;
  for (let i = 0; i < command.length; i++) {
    const arg = command[i] ?? "";
    if (arg === "--include-default-customizations" || arg === "--include_default_customizations") {
      const next = command[i + 1]?.trim().toLowerCase();
      if (next === "false" || next === "0") {
        disabled = true;
        i++;
      } else if (next === "true" || next === "1") {
        disabled = false;
        i++;
      } else {
        disabled = false;
      }
    } else if (
      arg.startsWith("--include-default-customizations=") ||
      arg.startsWith("--include_default_customizations=")
    ) {
      const value = arg
        .slice(arg.indexOf("=") + 1)
        .trim()
        .toLowerCase();
      if (value === "false" || value === "0") {
        disabled = true;
      } else if (value === "true" || value === "1") {
        disabled = false;
      }
    }
  }
  return disabled;
}

const ENV_BINARIES = new Set(["env", "/usr/bin/env", "/bin/env"]);
const ENV_VAR_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

interface ResolvedCommandEnv {
  env: NodeJS.ProcessEnv;
  homeUnset: boolean;
  execArgs: readonly string[];
}

function resolveCommandEnv(
  command: readonly string[] | undefined,
  parentEnv: NodeJS.ProcessEnv,
): ResolvedCommandEnv | null {
  let currentEnv: NodeJS.ProcessEnv = { ...parentEnv };
  let homeUnset = false;
  if (!command || command.length === 0) {
    return { env: currentEnv, homeUnset, execArgs: command ?? [] };
  }
  let i = 0;
  while (i < command.length && ENV_BINARIES.has(command[i] ?? "")) {
    i++;
    let optionsEnded = false;
    let sawAssignment = false;
    while (i < command.length) {
      const arg = command[i] ?? "";
      if (!optionsEnded && !sawAssignment) {
        if (arg === "--") {
          optionsEnded = true;
          i++;
          continue;
        }
        if (arg === "-") {
          currentEnv = {};
          homeUnset = true;
          optionsEnded = true;
          i++;
          continue;
        }
        if (arg === "--ignore-environment") {
          currentEnv = {};
          homeUnset = true;
          i++;
          continue;
        }
        if (arg === "--unset") {
          const name = command[i + 1];
          if (!name || !ENV_VAR_NAME.test(name)) return null;
          delete currentEnv[name];
          if (name === "HOME") homeUnset = true;
          i += 2;
          continue;
        }
        if (arg.startsWith("--unset=")) {
          const name = arg.slice("--unset=".length);
          if (!name || !ENV_VAR_NAME.test(name)) return null;
          delete currentEnv[name];
          if (name === "HOME") homeUnset = true;
          i++;
          continue;
        }
        if (arg.startsWith("--")) {
          return null;
        }
        if (arg.startsWith("-") && arg.length > 1) {
          for (let j = 1; j < arg.length; j++) {
            const flag = arg[j];
            if (flag === "i") {
              currentEnv = {};
              homeUnset = true;
            } else if (flag === "u") {
              const attached = arg.slice(j + 1);
              const name = attached || command[i + 1];
              if (!name || !ENV_VAR_NAME.test(name)) return null;
              delete currentEnv[name];
              if (name === "HOME") homeUnset = true;
              if (!attached) i++;
              break;
            } else {
              return null;
            }
          }
          i++;
          continue;
        }
      }
      const eq = arg.indexOf("=");
      if (eq > 0 && ENV_VAR_NAME.test(arg.slice(0, eq))) {
        const name = arg.slice(0, eq);
        const value = arg.slice(eq + 1);
        currentEnv[name] = value;
        if (name === "HOME") homeUnset = false;
        sawAssignment = true;
        i++;
        continue;
      }
      if (sawAssignment && arg.startsWith("-")) return null;
      if (eq >= 0 && !arg.startsWith("/") && !arg.startsWith("./")) return null;
      break;
    }
    if (i >= command.length) return null;
  }
  return { env: currentEnv, homeUnset, execArgs: command.slice(i) };
}

function antigravityMcpConfigPath(
  homeDir: string | undefined,
  resolved: ResolvedCommandEnv,
): string | null {
  const command = resolved.execArgs;
  if (command.length > 0) {
    let geminiDir: string | undefined;
    for (let i = 0; i < command.length; i++) {
      const arg = command[i] ?? "";
      let dir: string | undefined;
      if (arg === "--gemini-dir" || arg === "--gemini_dir") {
        dir = command[i + 1];
        i++;
      } else if (arg.startsWith("--gemini-dir=")) {
        dir = arg.slice("--gemini-dir=".length);
      } else if (arg.startsWith("--gemini_dir=")) {
        dir = arg.slice("--gemini_dir=".length);
      }
      if (dir && isAbsolute(dir)) {
        geminiDir = dir;
      }
    }
    if (geminiDir) {
      return join(geminiDir, "config/mcp_config.json");
    }
  }
  if (homeDir !== undefined) {
    return join(homeDir, ".gemini/config/mcp_config.json");
  }
  if (resolved.env.HOME !== undefined) {
    return isAbsolute(resolved.env.HOME)
      ? join(resolved.env.HOME, ".gemini/config/mcp_config.json")
      : null;
  }
  if (resolved.homeUnset) return null;
  return join(home(), ".gemini/config/mcp_config.json");
}

function globalAntigravityMcpEntryMatches(
  entry: unknown,
  server: AcpMcpServer,
  env: NodeJS.ProcessEnv,
): boolean {
  if (!entry || typeof entry !== "object" || Array.isArray(entry)) return false;
  const row = entry as Record<string, unknown>;
  if (row.disabled === true || row.enabled === false) return false;
  if (
    row.url !== undefined ||
    row.httpUrl !== undefined ||
    row.serverUrl !== undefined ||
    row.cwd !== undefined
  ) {
    return false;
  }
  if (row.type !== undefined && row.type !== "stdio") return false;
  if (row.command !== server.command) return false;
  const rawArgs = row.args === undefined ? [] : row.args;
  if (!Array.isArray(rawArgs) || rawArgs.length !== server.args.length) return false;
  for (let i = 0; i < server.args.length; i++) {
    if (rawArgs[i] !== server.args[i]) return false;
  }
  if (
    row.env !== undefined &&
    (typeof row.env !== "object" || row.env === null || Array.isArray(row.env))
  ) {
    return false;
  }
  const entryEnv = (row.env ?? {}) as Record<string, unknown>;
  const serverEnv = new Map(server.env.map(({ name, value }) => [name, value]));
  for (const [name, value] of serverEnv) {
    if (Object.hasOwn(entryEnv, name)) {
      if (entryEnv[name] !== value) return false;
    } else if (env[name] !== value) {
      return false;
    }
  }
  for (const [key, value] of Object.entries(entryEnv)) {
    if (typeof value !== "string") return false;
    if (serverEnv.has(key)) {
      if (serverEnv.get(key) !== value) return false;
    } else if (env[key] !== value) {
      return false;
    }
  }
  return true;
}

/**
 * Returns session-scoped Kite MCP servers for Antigravity, omitting entries
 * already identically configured in Antigravity's global `mcp_config.json`
 * (which already inherit `process.env`, including `KITE_SESSION_ID`).
 * Prevents Antigravity from spawning duplicate MCP processes and hashed copies.
 */
export function antigravityMcpServers(
  env: NodeJS.ProcessEnv = process.env,
  options?: {
    command?: readonly string[] | undefined;
    which?: ((command: string) => string | null) | undefined;
    exists?: ((path: string) => boolean) | undefined;
    homeDir?: string | undefined;
    readText?: ((path: string) => string | null) | undefined;
  },
): AcpMcpServer[] {
  const homeDir = options?.homeDir ?? (env.HOME && isAbsolute(env.HOME) ? env.HOME : home());
  const servers = kiteMcpServers(env, options?.which, options?.exists, homeDir);
  if (servers.length === 0) return servers;
  const resolved = resolveCommandEnv(options?.command, env);
  if (!resolved || defaultCustomizationsDisabled(resolved.execArgs)) return servers;
  const configPath = antigravityMcpConfigPath(options?.homeDir, resolved);
  if (!configPath) return servers;
  const readText = options?.readText ?? defaultReadText;
  const raw = readText(configPath);
  if (!raw) return servers;
  let globalServers: Record<string, unknown>;
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return servers;
    const mcpServers = (parsed as Record<string, unknown>).mcpServers;
    if (!mcpServers || typeof mcpServers !== "object" || Array.isArray(mcpServers)) return servers;
    globalServers = mcpServers as Record<string, unknown>;
  } catch {
    return servers;
  }
  return servers.filter(
    (server) => !globalAntigravityMcpEntryMatches(globalServers[server.name], server, resolved.env),
  );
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

function workspaceDiskWarning({ cwd, statfs = statfsSync }: KitePromptOptions): string | null {
  if (!cwd) return null;
  try {
    // bavail excludes blocks reserved for privileged processes.
    const { blocks, bsize, bavail } = statfs(cwd);
    if (![blocks, bsize, bavail].every(Number.isSafeInteger)) return null;
    if (blocks <= 0 || bsize <= 0 || bavail < 0 || bavail > blocks) return null;
    return bavail * bsize <= LOW_DISK_GIB * 2 ** 30
      ? `- WARNING — The workspace disk has ${LOW_DISK_GIB} GiB or less available.`
      : null;
  } catch {
    return null;
  }
}

export function kiteSystemPrompt(options: KitePromptOptions = {}): string {
  const indexBlock = renderProjectMemoryIndex(options);
  const prompt = indexBlock ? `${KITE_SYSTEM_PROMPT}\n\n${indexBlock}` : KITE_SYSTEM_PROMPT;
  // Only a fixed warning may follow the cacheable instructions and memory index.
  const warning = workspaceDiskWarning(options);
  return warning ? `${prompt}\n${warning}` : prompt;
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
  const support = optionalObject(capabilities._meta).systemPrompt;
  const append = typeof support === "boolean" ? support : optionalObject(support).append;
  if (append !== true) return undefined;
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
  ownerSocket?: string,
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
    // A fresh app-server has no thread ID yet. Bind just its ACP MCP transport
    // to the owner, never to an ID inherited from the process opening the pane.
    if (server.name === "kite_acp" && ownerSocket) {
      args.push(
        "-c",
        `mcp_servers.kite_acp.env.KITE_CODEX_MCP_SOCKET=${JSON.stringify(ownerSocket)}`,
      );
    }
    for (const pair of server.env) {
      if (pair.name === "KITE_SESSION_ID") continue;
      args.push("-c", `mcp_servers.${server.name}.env.${pair.name}=${JSON.stringify(pair.value)}`);
    }
  }
  return args;
}
