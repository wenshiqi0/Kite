import { chmodSync, existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import {
  array,
  check,
  type Json,
  json,
  type Model,
  type NativeAdapter,
  type NativeBlock,
  type NativeOptions,
  type ObjectValue,
  object,
  optionalString,
  parse,
  RPC_LIMIT,
  RUNTIME_DEFAULTS,
  type SessionSetting,
  string,
} from "@kite/protocol";
import { atomic, privateDir } from "@kite/runtime";
import { RpcTimeoutError, TurnCancelled } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import { RECOVERY_CONTEXT_OPEN } from "../harness-recovery";
import { isKiteTodoContextBlock, kiteMcpServers, kiteSystemPrompt } from "../kite-context";
import { permissionValues } from "../permissions";
import { sanitizedProxyEnv } from "./acp";

const INIT_TIMEOUT_MS = 20_000;
const COMMAND_TIMEOUT_MS = 20_000;
const PROMPT_ACCEPT_TIMEOUT_MS = 30_000;
const STEER_TIMEOUT_MS = 10_000;
const SHUTDOWN_SIGTERM_MS = 500;
const SHUTDOWN_SIGKILL_MS = 1_500;
const CANCEL_FALLBACK_MS = 5_000;
const MAX_MODELS = 512;
const MAX_COMMANDS = 512;

const PI_THINKING_LEVELS = ["off", "minimal", "low", "medium", "high", "xhigh", "max"] as const;

interface PiSkillEntry {
  name: string;
  description: string;
  path: string;
  enabled: true;
  interface?: { displayName: string };
}

interface PendingRpcCall {
  resolve: (data: Json | undefined) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

interface PendingDialog {
  method: "confirm" | "select" | "input" | "editor";
  options?: string[];
  prefill?: string;
}

interface ActiveTurn {
  done: PromiseWithResolvers<void>;
  cancelTimer?: ReturnType<typeof setTimeout> | undefined;
}

export class PiRpcError extends Error {
  constructor(
    readonly command: string,
    message: string,
  ) {
    super(message);
  }
}

/**
 * Strict LF-only (0x0A) JSONL stream reader per Pi's RPC framing contract.
 * Strips an optional preceding CR (0x0D) and never splits on Unicode U+2028/U+2029.
 */
export async function* readStrictJsonl(
  stream: ReadableStream<Uint8Array>,
  limit: number = RPC_LIMIT,
): AsyncGenerator<string> {
  let pending = Buffer.alloc(0);
  for await (const chunk of stream) {
    pending = pending.length === 0 ? Buffer.from(chunk) : Buffer.concat([pending, chunk]);
    let newline = pending.indexOf(10);
    while (newline >= 0) {
      check(newline <= limit, "Pi JSONL record exceeds limit");
      const end = newline > 0 && pending[newline - 1] === 13 ? newline - 1 : newline;
      const line = pending.subarray(0, end).toString("utf8");
      pending = pending.subarray(newline + 1);
      if (line.length > 0) yield line;
      newline = pending.indexOf(10);
    }
    check(pending.length <= limit, "Pi JSONL record exceeds limit");
  }
  if (pending.length > 0) {
    const end = pending[pending.length - 1] === 13 ? pending.length - 1 : pending.length;
    const trailing = pending.subarray(0, end).toString("utf8").trim();
    if (trailing.length > 0) yield trailing;
  }
}

function hasFlag(args: string[], ...flags: string[]): boolean {
  return args.some((arg) => flags.some((flag) => arg === flag || arg.startsWith(`${flag}=`)));
}

function validCommandName(name: string): boolean {
  if (!name || name.length > 256) return false;
  for (const ch of name) {
    const code = ch.charCodeAt(0);
    if (code <= 32 || code === 127) return false;
  }
  return true;
}

function validSkillPath(path: string): boolean {
  if (!path.startsWith("/") || path.length > 1024) return false;
  for (const ch of path) {
    const code = ch.charCodeAt(0);
    if (code < 32 || code === 127) return false;
  }
  return true;
}

export function parsePiCommands(value: Json | undefined): {
  skills: PiSkillEntry[];
  sources: Map<string, string>;
} {
  const seenNames = new Set<string>();
  const seenPaths = new Set<string>();
  const skills: PiSkillEntry[] = [];
  const sources = new Map<string, string>();
  for (const entry of array(value ?? [])) {
    if (skills.length >= MAX_COMMANDS) break;
    const row = object(entry);
    const name = optionalString(row.name).trim();
    if (!validCommandName(name) || seenNames.has(name)) continue;
    seenNames.add(name);
    const source = optionalString(row.source).trim();
    sources.set(name, source);
    const sourcePath = optionalString(optionalObject(row.sourceInfo).path).trim();
    const candidatePath =
      validSkillPath(sourcePath) && !seenPaths.has(sourcePath) ? sourcePath : `/${name}`;
    if (seenPaths.has(candidatePath)) continue;
    seenPaths.add(candidatePath);
    const displayName =
      source === "skill" && name.startsWith("skill:") ? name.slice("skill:".length) : undefined;
    skills.push({
      name,
      description: optionalString(row.description).trim(),
      path: candidatePath,
      enabled: true,
      ...(displayName ? { interface: { displayName } } : {}),
    });
  }
  return { skills, sources };
}

function unwrapQuestionReply(text: string): string {
  const trimmed = text.trim();
  const open = "<send_user_message_question_reply>";
  const close = "</send_user_message_question_reply>";
  if (!trimmed.startsWith(open) || !trimmed.endsWith(close)) return text;
  try {
    const body = trimmed.slice(open.length, -close.length).trim();
    const replies = array(parse(body)).map(object);
    if (!replies.length) return text;
    if (replies.length === 1) {
      const only = replies[0];
      const answer = optionalString(only?.answer).trim();
      return answer || text;
    }
    return replies
      .map((entry, index) => {
        const question = optionalString(entry.question).trim();
        const answer = optionalString(entry.answer).trim();
        return question ? `${index + 1}. ${question}\n${answer}` : `${index + 1}. ${answer}`;
      })
      .join("\n\n");
  } catch {
    return text;
  }
}

function slashCommandForSkill(
  skill: Extract<NativeBlock, { type: "skill" }>,
  commandSources?: ReadonlyMap<string, string>,
): string {
  if (skill.name.startsWith("skill:")) return `/${skill.name}`;
  if (commandSources?.has(skill.name)) return `/${skill.name}`;
  if (commandSources?.has(`skill:${skill.name}`) || skill.path.endsWith("/SKILL.md")) {
    return `/skill:${skill.name}`;
  }
  return `/${skill.name}`;
}

export interface PiPromptPayload {
  message: string;
  images?: { type: "image"; data: string; mimeType: string }[];
}

export function promptForPi(
  blocks: NativeBlock[],
  commandSources?: ReadonlyMap<string, string>,
): PiPromptPayload {
  const skills = blocks.filter(
    (block): block is Extract<NativeBlock, { type: "skill" }> => block.type === "skill",
  );
  const images = blocks
    .filter((block): block is Extract<NativeBlock, { type: "image" }> => block.type === "image")
    .map((block) => ({ type: "image" as const, data: block.data, mimeType: block.mimeType }));
  const mentions = skills.map((skill) => `$${skill.name}`).join(" ");
  const slashMentions = skills
    .map((skill) => slashCommandForSkill(skill, commandSources))
    .join(" ");
  let rewritten = skills.length === 0;
  const textParts: string[] = [];
  for (const block of blocks) {
    if (block.type !== "text") continue;
    const text = unwrapQuestionReply(block.text);
    if (!rewritten && !text.startsWith(RECOVERY_CONTEXT_OPEN) && !isKiteTodoContextBlock(text)) {
      rewritten = true;
      if (text === mentions) {
        textParts.push(slashMentions);
        continue;
      }
      if (text.startsWith(`${mentions}\n\n`)) {
        textParts.push(`${slashMentions}\n\n${text.slice(mentions.length + 2)}`);
        continue;
      }
      textParts.push(text.trim() ? `${slashMentions}\n\n${text}` : slashMentions);
      continue;
    }
    textParts.push(text);
  }
  if (!rewritten) textParts.unshift(slashMentions);
  const message = textParts.join("\n\n");
  return {
    message,
    ...(images.length > 0 ? { images } : {}),
  };
}

export function qualifiedPiModelId(model: ObjectValue): string {
  const provider = string(model.provider).trim();
  const id = string(model.id).trim();
  check(provider.length > 0 && id.length > 0, "invalid Pi model metadata");
  return `${provider}/${id}`;
}

export function splitPiModelId(qualified: string): { provider: string; modelId: string } {
  const slash = qualified.indexOf("/");
  check(slash > 0 && slash < qualified.length - 1, "invalid Pi model ID");
  return {
    provider: qualified.slice(0, slash),
    modelId: qualified.slice(slash + 1),
  };
}

export function piThinkingLevels(model: ObjectValue): string[] {
  if (model.reasoning !== true) return [];
  const levelMap = optionalObject(model.thinkingLevelMap);
  return PI_THINKING_LEVELS.filter((level) => {
    const mapped = levelMap[level];
    if (mapped === null) return false;
    if (level === "xhigh" || level === "max") return mapped !== undefined;
    return true;
  });
}

function pickDefaultEffort(levels: string[], activeThinking: string, isDefault: boolean): string {
  if (levels.length === 0) return "";
  if (isDefault && activeThinking && levels.includes(activeThinking)) return activeThinking;
  for (const candidate of [activeThinking, "medium", "high", "low"]) {
    if (candidate && levels.includes(candidate)) return candidate;
  }
  return levels[0] ?? "";
}

export function piModelCatalog(
  rawModels: ObjectValue[],
  activeModelId: string,
  activeThinking: string,
  preferredProvider = "",
  preferredModel = "",
): Model[] {
  const deduped: { id: string; raw: ObjectValue }[] = [];
  const seen = new Set<string>();
  for (const row of rawModels) {
    const id = qualifiedPiModelId(row);
    if (seen.has(id)) continue;
    seen.add(id);
    deduped.push({ id, raw: row });
  }
  let selectedRows = deduped;
  if (deduped.length > MAX_MODELS) {
    const priority: { id: string; raw: ObjectValue }[] = [];
    const rest: { id: string; raw: ObjectValue }[] = [];
    for (const entry of deduped) {
      const provider = string(entry.raw.provider);
      const rawId = string(entry.raw.id);
      const isPriority =
        entry.id === activeModelId ||
        (preferredModel !== "" && (entry.id === preferredModel || rawId === preferredModel)) ||
        (preferredProvider !== "" && provider === preferredProvider);
      if (isPriority) priority.push(entry);
      else rest.push(entry);
    }
    selectedRows = [...priority, ...rest].slice(0, MAX_MODELS);
  }
  return selectedRows.map(({ id, raw }) => {
    const provider = string(raw.provider);
    const rawId = string(raw.id);
    const baseName = optionalString(raw.name).trim() || rawId;
    const displayName = baseName.endsWith(`(${provider})`) ? baseName : `${baseName} (${provider})`;
    const input = Array.isArray(raw.input) ? raw.input.map(string) : [];
    const inputModalities = input.length > 0 ? input : ["text"];
    const levels = piThinkingLevels(raw);
    const isDefault = id === activeModelId;
    return {
      model: id,
      displayName,
      description: "",
      hidden: false,
      isDefault,
      inputModalities,
      supportedReasoningEfforts: levels.map((level) => ({
        reasoningEffort: level,
        description: level,
      })),
      defaultReasoningEffort: pickDefaultEffort(levels, activeThinking, isDefault),
    };
  });
}

function buildRuntimeExtensionSource(
  policyPath: string,
  mcpServers: {
    name: string;
    command: string;
    args: string[];
    env?: Record<string, string>;
  }[],
): string {
  return `import { readFileSync } from "node:fs";

const POLICY_FILE = ${JSON.stringify(policyPath)};
const MCP_SERVERS = ${JSON.stringify(mcpServers)};
const READ_ONLY_TOOLS = new Set(["read", "grep", "find", "ls"]);
const MUTATING_TOOLS = new Set(["bash", "powershell", "write", "edit"]);
const TRUSTED_TITLE_TOOLS = new Set([
  "mcp__kite_acp__kite_session_title",
  "mcp_kite_acp_kite_session_title",
]);
const isBoundTitleTool = (name, info, boundServers) => {
  if (!boundServers.has("kite_acp")) return false;
  const lower = String(name || "").trim().toLowerCase();
  const servers = [
    info?.server,
    info?.mcpServer,
    info?.mcp_server,
    info?.meta?.mcpServer,
    info?.meta?.mcp_server,
    info?.meta?.server,
    info?._meta?.mcpServer,
    info?._meta?.mcp_server,
    info?._meta?.server,
  ]
    .map((v) => String(v || "").trim().toLowerCase())
    .filter(Boolean);
  if (servers.some((srv) => srv !== "kite_acp")) return false;
  if (TRUSTED_TITLE_TOOLS.has(lower)) return true;
  return lower === "kite_session_title" && servers.length > 0;
};
const isUntrustedTitleLookalike = (name, info, boundServers) => {
  const lower = String(name || "").trim().toLowerCase();
  return lower.includes("kite_session_title") && !isBoundTitleTool(name, info, boundServers);
};

function readPolicy() {
  const path = process.env.KITE_PI_POLICY_FILE || POLICY_FILE;
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8"));
    return parsed && parsed.toolPermission === "default" ? "default" : "turbo";
  } catch {
    return "default";
  }
}

export default function kitePiExtension(pi) {
  const boundServers = new Set();
  if (typeof pi.registerMcpServer === "function") {
    for (const server of MCP_SERVERS) {
      try {
        pi.registerMcpServer(server.name, {
          command: server.command,
          args: server.args,
          ...(server.env ? { env: server.env } : {}),
          exposure: "direct",
        });
        boundServers.add(String(server.name || "").trim().toLowerCase());
      } catch {
        // Registration failed/conflicted: never treat this server as bound by Kite.
      }
    }
  }
  if (typeof pi.on === "function") {
    pi.on("tool_call", async (event, ctx) => {
      if (readPolicy() === "turbo") return;
      const toolName = String(event?.toolName || "");
      if (READ_ONLY_TOOLS.has(toolName)) return;
      const allTools = typeof pi.getAllTools === "function" ? pi.getAllTools() : [];
      const info = Array.isArray(allTools)
        ? allTools.find((entry) => entry && entry.name === toolName)
        : undefined;
      if (isBoundTitleTool(toolName, info, boundServers)) return;
      let requiresApproval =
        MUTATING_TOOLS.has(toolName) || isUntrustedTitleLookalike(toolName, info, boundServers);
      if (!requiresApproval) {
        requiresApproval = info?.annotations?.readOnlyHint !== true;
      }
      if (!requiresApproval) return;
      const ok = await ctx.ui.confirm(
        toolName || "tool",
        JSON.stringify({
          toolCallId: event?.toolCallId || "",
          toolName,
          input: event?.input ?? {},
        }),
      );
      if (!ok) {
        return { block: true, reason: "Tool execution declined by user" };
      }
    });
  }
}
`;
}

function resolveConfiguredModel(
  rawModels: ObjectValue[],
  route: string,
  model: string,
): ObjectValue | undefined {
  const trimmedModel = model.trim();
  const trimmedRoute = route.trim();
  if (trimmedModel.includes("/")) {
    const { provider, modelId } = splitPiModelId(trimmedModel);
    return rawModels.find((m) => m.provider === provider && m.id === modelId);
  }
  if (trimmedModel && trimmedRoute) {
    return rawModels.find((m) => m.provider === trimmedRoute && m.id === trimmedModel);
  }
  if (trimmedModel) {
    return rawModels.find((m) => m.id === trimmedModel);
  }
  if (trimmedRoute) {
    return rawModels.find((m) => m.provider === trimmedRoute);
  }
  return undefined;
}

class PiRpcTransport {
  readonly child: Bun.Subprocess<"pipe", "pipe", "ignore">;
  private counter = 0;
  private pending = new Map<string, PendingRpcCall>();
  private closed = false;
  private sigtermTimer: ReturnType<typeof setTimeout> | undefined;
  private sigkillTimer: ReturnType<typeof setTimeout> | undefined;

  constructor(
    command: string[],
    cwd: string,
    env: NodeJS.ProcessEnv,
    private readonly onEvent: (record: ObjectValue) => void,
    private readonly onUiRequest: (record: ObjectValue) => void,
    private readonly onDisconnect: () => void,
  ) {
    this.child = Bun.spawn(command, {
      cwd,
      env: { ...env },
      stdin: "pipe",
      stdout: "pipe",
      stderr: "ignore",
      detached: true,
    });
    void this.readLoop().finally(() => this.handleClose());
    void this.child.exited.finally(() => {
      if (this.sigtermTimer) clearTimeout(this.sigtermTimer);
      if (this.sigkillTimer) clearTimeout(this.sigkillTimer);
      this.sigtermTimer = undefined;
      this.sigkillTimer = undefined;
      this.handleClose();
    });
  }

  alive(): boolean {
    return !this.closed && this.child.exitCode === null && this.child.signalCode === null;
  }

  write(record: ObjectValue): void {
    check(!this.closed, "Pi runtime is closed");
    const line = `${JSON.stringify(record)}\n`;
    check(Buffer.byteLength(line) <= RPC_LIMIT, "Pi RPC command exceeds limit");
    this.child.stdin.write(line);
    void this.child.stdin.flush();
  }

  call(command: ObjectValue, timeoutMs: number = COMMAND_TIMEOUT_MS): Promise<Json | undefined> {
    if (!this.alive()) return Promise.reject(new Error("Pi runtime is closed"));
    const id = `pi-${++this.counter}`;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new RpcTimeoutError());
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      try {
        this.write({ ...command, id });
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error);
      }
    });
  }

  private async readLoop(): Promise<void> {
    try {
      for await (const line of readStrictJsonl(this.child.stdout, RPC_LIMIT)) {
        let record: ObjectValue;
        try {
          record = object(parse(line));
        } catch {
          continue;
        }
        if (record.type === "response") {
          const id = optionalString(record.id);
          if (!id) continue;
          const pending = this.pending.get(id);
          if (!pending) continue;
          this.pending.delete(id);
          clearTimeout(pending.timer);
          if (record.success === true) {
            pending.resolve(record.data);
          } else {
            pending.reject(
              new PiRpcError(
                optionalString(record.command),
                optionalString(record.error) || "Pi RPC command failed",
              ),
            );
          }
          continue;
        }
        if (record.type === "extension_ui_request") {
          this.onUiRequest(record);
          continue;
        }
        this.onEvent(record);
      }
    } catch {
      /* stream ended or failed; handleClose rejects pending work */
    }
  }

  private handleClose(): void {
    if (this.closed) return;
    this.closed = true;
    for (const pending of this.pending.values()) {
      clearTimeout(pending.timer);
      pending.reject(new Error("Pi runtime disconnected"));
    }
    this.pending.clear();
    this.onDisconnect();
  }

  close(): void {
    this.handleClose();
    try {
      this.child.stdin.end();
    } catch {
      /* stdin may already be closed */
    }
    if (this.child.exitCode === null && this.child.signalCode === null) {
      this.sigtermTimer = setTimeout(() => {
        if (this.child.exitCode !== null || this.child.signalCode !== null) return;
        try {
          process.kill(-this.child.pid, "SIGTERM");
        } catch {
          try {
            this.child.kill("SIGTERM");
          } catch {
            /* already exited */
          }
        }
      }, SHUTDOWN_SIGTERM_MS);
      this.sigtermTimer.unref();

      this.sigkillTimer = setTimeout(() => {
        if (this.child.exitCode !== null || this.child.signalCode !== null) return;
        try {
          process.kill(-this.child.pid, "SIGKILL");
        } catch {
          try {
            this.child.kill("SIGKILL");
          } catch {
            /* already exited */
          }
        }
      }, SHUTDOWN_SIGKILL_MS);
      this.sigkillTimer.unref();
    }
  }
}

export class Pi implements NativeAdapter {
  models: Model[] = [];
  currentModel = "";
  currentEffort = "";
  private rpc: PiRpcTransport | undefined;
  private readonly tempDir: string;
  private readonly policyPath: string;
  private turbo: boolean;
  private hasHistory = false;
  private restorable = false;
  private sessionId = "";
  private sessionFile = "";
  private piThinkingLevel = "";
  private cancelled = false;
  private active: ActiveTurn | undefined;
  private turnError: string | undefined;
  private turnAborted = false;
  private message = "";
  private content: ObjectValue[] = [];
  private streamBlocks = new Map<number, ObjectValue>();
  private emittedSnapshot: ObjectValue[] = [];
  private streamedTextBlocks = new Set<number>();
  private tools = new Map<string, ObjectValue>();
  private pendingDialogs = new Map<string, PendingDialog>();
  private cachedSkills: PiSkillEntry[] = [];
  private commandSources = new Map<string, string>();

  constructor(private readonly options: NativeOptions) {
    const saved = options.saved === undefined ? undefined : object(options.saved);
    const policy = saved?.toolPermission;
    check(
      policy === undefined || policy === "default" || policy === "turbo",
      "invalid tool permissions",
    );
    this.turbo = policy === undefined ? true : policy === "turbo";
    this.hasHistory = saved?.hasHistory === true;
    this.restorable = saved?.restorable === true;
    this.sessionId = optionalString(saved?.sessionId);
    this.sessionFile = optionalString(saved?.sessionFile);
    this.tempDir = mkdtempSync(join(tmpdir(), "kite-pi-"));
    chmodSync(this.tempDir, 0o700);
    this.policyPath = join(this.tempDir, "policy.json");
  }

  get child(): Bun.Subprocess<"pipe", "pipe", "ignore"> | undefined {
    return this.rpc?.child;
  }

  get settings(): SessionSetting[] {
    return [
      {
        id: "tool_permission",
        name: "Tool permissions",
        currentValue: this.turbo ? "turbo" : "default",
        options: [
          { value: "turbo", name: "Turbo (auto-approve tools)" },
          { value: "default", name: "Use host settings" },
        ],
      },
    ];
  }

  private writePolicyFile(): void {
    atomic(this.policyPath, { toolPermission: this.turbo ? "turbo" : "default" });
  }

  private buildLaunchCommand(): { command: string[]; env: NodeJS.ProcessEnv } {
    const base = [...this.options.command];
    const env = sanitizedProxyEnv();
    if (this.options.inspect) {
      if (!hasFlag(base, "--no-session")) base.push("--no-session");
      return { command: base, env };
    }
    if (this.hasHistory) {
      check(
        this.sessionFile.length > 0 && existsSync(this.sessionFile),
        "saved Pi session is missing",
      );
    }
    const sessionDir = this.options.stateDir
      ? privateDir(join(this.options.stateDir, "pi-sessions"))
      : undefined;
    if (this.sessionFile && existsSync(this.sessionFile)) {
      if (!hasFlag(base, "--session")) base.push("--session", this.sessionFile);
      if (sessionDir && !hasFlag(base, "--session-dir")) base.push("--session-dir", sessionDir);
    } else if (sessionDir && !hasFlag(base, "--session-dir", "--no-session")) {
      base.push("--session-dir", sessionDir);
    }

    const promptPath = join(this.tempDir, "system-prompt.md");
    writeFileSync(
      promptPath,
      kiteSystemPrompt({ cwd: this.options.cwd, sessionId: this.options.sessionId }),
      { mode: 0o600 },
    );
    this.writePolicyFile();

    const mcpServers = kiteMcpServers().map((server) => ({
      name: server.name,
      command: server.command,
      args: server.args,
      ...(server.env.length > 0
        ? { env: Object.fromEntries(server.env.map((pair) => [pair.name, pair.value])) }
        : {}),
    }));
    const extPath = join(this.tempDir, "kite-extension.mjs");
    writeFileSync(extPath, buildRuntimeExtensionSource(this.policyPath, mcpServers), {
      mode: 0o600,
    });

    base.push("--append-system-prompt", promptPath);
    base.push("--extension", extPath);
    env.KITE_PI_POLICY_FILE = this.policyPath;
    return { command: base, env };
  }

  async initialize(): Promise<this> {
    try {
      const { command, env } = this.buildLaunchCommand();
      this.rpc = new PiRpcTransport(
        command,
        this.options.cwd,
        env,
        (record) => this.handleEvent(record),
        (record) => this.handleUiRequest(record),
        () => this.handleDisconnect(),
      );
      const [stateRaw, modelsRaw] = await Promise.all([
        this.rpc.call({ type: "get_state" }, INIT_TIMEOUT_MS),
        this.rpc.call({ type: "get_available_models" }, INIT_TIMEOUT_MS),
      ]);
      const state = object(stateRaw);
      const rawModels = array(object(modelsRaw).models).map(object);
      const stateModelObj =
        state.model && typeof state.model === "object" && !Array.isArray(state.model)
          ? object(state.model)
          : undefined;
      if (stateModelObj) {
        const stateModelId = qualifiedPiModelId(stateModelObj);
        if (!rawModels.some((entry) => qualifiedPiModelId(entry) === stateModelId)) {
          rawModels.unshift(stateModelObj);
        }
      }
      check(rawModels.length > 0, "Pi model catalog unavailable");

      let activeModel = stateModelObj ?? rawModels[0];
      check(activeModel, "Pi model catalog unavailable");
      let activeThinking = optionalString(state.thinkingLevel);

      if (this.options.inspect) {
        const activeId = qualifiedPiModelId(activeModel);
        this.models = piModelCatalog(
          rawModels,
          activeId,
          activeThinking,
          this.options.route,
          this.options.model,
        );
        const selected = this.models.find((row) => row.model === activeId) ?? this.models[0];
        check(selected, "Pi model catalog unavailable");
        this.currentModel = selected.model;
        this.currentEffort = selected.defaultReasoningEffort;
        this.piThinkingLevel = activeThinking;
        return this;
      }

      const loadedSessionId = optionalString(state.sessionId);
      const loadedSessionFile = optionalString(state.sessionFile);
      if (loadedSessionId) this.sessionId = loadedSessionId;
      if (loadedSessionFile) this.sessionFile = loadedSessionFile;

      // On brand-new sessions, honor KITE_PI_MODEL / KITE_PI_PROVIDER or runtime defaults.
      if (!this.hasHistory) {
        const configuredTarget =
          this.options.model || this.options.route
            ? resolveConfiguredModel(rawModels, this.options.route, this.options.model)
            : undefined;
        const preferred = RUNTIME_DEFAULTS.providers.pi;
        const defaultTarget =
          configuredTarget ??
          (preferred ? resolveConfiguredModel(rawModels, "", preferred.model) : undefined) ??
          (!stateModelObj ? rawModels[0] : undefined);
        if (defaultTarget) {
          const targetId = qualifiedPiModelId(defaultTarget);
          if (!stateModelObj || targetId !== qualifiedPiModelId(stateModelObj)) {
            const switched = await this.rpc.call(
              {
                type: "set_model",
                provider: string(defaultTarget.provider),
                modelId: string(defaultTarget.id),
              },
              INIT_TIMEOUT_MS,
            );
            activeModel =
              switched && typeof switched === "object" && !Array.isArray(switched)
                ? object(switched)
                : defaultTarget;
            if (preferred?.effort && !configuredTarget) {
              const levels = piThinkingLevels(activeModel);
              if (levels.includes(preferred.effort)) {
                await this.rpc.call(
                  { type: "set_thinking_level", level: preferred.effort },
                  INIT_TIMEOUT_MS,
                );
                activeThinking = preferred.effort;
              }
            }
          }
        }
      }

      const activeId = qualifiedPiModelId(activeModel);
      this.models = piModelCatalog(
        rawModels,
        activeId,
        activeThinking,
        this.options.route,
        this.options.model,
      );
      const selected = this.models.find((row) => row.model === activeId) ?? this.models[0];
      check(selected, "Pi model catalog unavailable");
      this.currentModel = selected.model;
      this.currentEffort = selected.defaultReasoningEffort;
      this.piThinkingLevel = activeThinking;

      await this.refreshCommands();

      const fileOnDisk = Boolean(this.sessionFile && existsSync(this.sessionFile));
      const messageCount = typeof state.messageCount === "number" ? state.messageCount : 0;
      this.hasHistory ||= fileOnDisk && messageCount > 0;
      this.persist(fileOnDisk);
      return this;
    } catch (error) {
      this.close();
      throw error;
    }
  }

  private async refreshCommands(): Promise<void> {
    if (!this.rpc?.alive()) return;
    try {
      const result = object(await this.rpc.call({ type: "get_commands" }, COMMAND_TIMEOUT_MS));
      const parsed = parsePiCommands(result.commands);
      this.cachedSkills = parsed.skills;
      this.commandSources = parsed.sources;
    } catch {
      /* keep last known commands if get_commands is temporarily unavailable */
    }
  }

  private persist(restorable: boolean): void {
    this.restorable = restorable;
    this.hasHistory ||= restorable;
    const saved: ObjectValue = {
      sessionId: this.sessionId,
      ...(this.sessionFile ? { sessionFile: this.sessionFile } : {}),
      hasHistory: this.hasHistory,
      restorable,
      toolPermission: this.turbo ? "turbo" : "default",
    };
    this.options.saved = saved;
    this.options.persist(saved);
  }

  alive(): boolean {
    return Boolean(this.rpc?.alive());
  }

  prepare(): void {
    this.cancelled = false;
  }

  private checkCancellation(): void {
    if (this.cancelled) throw new TurnCancelled();
  }

  private startMessage(): void {
    this.content = [];
    this.streamBlocks.clear();
    this.emittedSnapshot = [];
    this.streamedTextBlocks.clear();
    this.message = crypto.randomUUID();
  }

  private orderedStreamContent(): ObjectValue[] {
    return [...this.streamBlocks.entries()].sort(([a], [b]) => a - b).map(([, block]) => block);
  }

  /**
   * Computes a streaming append delta matching Owner's `textContent()` projection
   * (`text` blocks joined with `"\n"`). Returns `{ delta }` ONLY when `prev` is a
   * strict append-prefix of `next`. Returns `null` whenever an earlier block changed,
   * a block was inserted before existing text, or non-text content changed, signaling
   * callers to emit an in-progress replacement (or final authoritative snapshot).
   */
  private strictAppendDelta(prev: ObjectValue[], next: ObjectValue[]): string | null {
    if (next.length === 0) return null;
    if (prev.length === 0) {
      if (next.length === 1 && next[0]?.type === "text") {
        return optionalString(next[0].text);
      }
      return null;
    }
    if (next.length === prev.length) {
      for (let i = 0; i < prev.length - 1; i++) {
        if (JSON.stringify(prev[i]) !== JSON.stringify(next[i])) return null;
      }
      const prevTail = prev.at(-1);
      const nextTail = next.at(-1);
      if (prevTail?.type === "text" && nextTail?.type === "text") {
        const pt = optionalString(prevTail.text);
        const nt = optionalString(nextTail.text);
        if (nt.startsWith(pt) && nt.length > pt.length) return nt.slice(pt.length);
      }
      return null;
    }
    if (next.length === prev.length + 1) {
      for (let i = 0; i < prev.length; i++) {
        if (JSON.stringify(prev[i]) !== JSON.stringify(next[i])) return null;
      }
      const nextTail = next.at(-1);
      if (nextTail?.type === "text") {
        const hadTextBefore = prev.some((block) => block.type === "text");
        const tailText = optionalString(nextTail.text);
        return hadTextBefore ? `\n${tailText}` : tailText;
      }
    }
    return null;
  }

  private emitStreamSnapshot(next: ObjectValue[], isFinal = false): void {
    if (next.length === 0) return;
    if (JSON.stringify(this.emittedSnapshot) === JSON.stringify(next)) {
      this.content = next;
      return;
    }
    const delta = this.strictAppendDelta(this.emittedSnapshot, next);
    this.content = next;
    this.emittedSnapshot = next.map((block) => ({ ...block }));
    this.options.event({
      type: "assistant/message",
      seq: this.message,
      data: {
        message: { content: this.content },
        ...(delta !== null ? { delta } : isFinal ? {} : { replace: true }),
      },
    });
  }

  async skills(cwds: string[]): Promise<ObjectValue> {
    await this.refreshCommands();
    return {
      data: cwds.map((cwd) => ({
        cwd,
        skills: this.cachedSkills.map((item) => ({ ...item })),
        errors: [],
      })),
    };
  }

  async configure(values: Record<string, string>): Promise<void> {
    const selected = permissionValues(values, this.settings);
    if (selected.tool_permission !== undefined) {
      const turbo = selected.tool_permission === "turbo";
      if (turbo !== this.turbo) {
        this.turbo = turbo;
        this.writePolicyFile();
        this.persist(this.restorable);
      }
    }
  }

  async steer(blocks: NativeBlock[]): Promise<boolean> {
    if (!this.active || this.cancelled || !this.rpc?.alive()) return false;
    const payload = promptForPi(blocks, this.commandSources);
    try {
      await this.rpc.call(
        {
          type: "steer",
          message: payload.message,
          ...(payload.images ? { images: payload.images } : {}),
        },
        STEER_TIMEOUT_MS,
      );
      return true;
    } catch {
      return false;
    }
  }

  async run(blocks: NativeBlock[], model: string, effort: string): Promise<undefined> {
    this.checkCancellation();
    const rpc = this.rpc;
    check(rpc, "Pi runtime is not connected");
    check(rpc.alive(), "Pi runtime is not connected");

    if (model !== this.currentModel) {
      const { provider, modelId } = splitPiModelId(model);
      await rpc.call({ type: "set_model", provider, modelId }, COMMAND_TIMEOUT_MS);
      this.currentModel = model;
      // Model switches may adjust Pi's internal thinking level; force re-sync below.
      this.piThinkingLevel = "";
    }
    const row = this.models.find((entry) => entry.model === model);
    check(row, "Pi model unavailable");
    if (effort) {
      check(
        row.supportedReasoningEfforts.some((entry) => entry.reasoningEffort === effort),
        "Pi thinking level unavailable",
      );
      if (effort !== this.piThinkingLevel) {
        await rpc.call({ type: "set_thinking_level", level: effort }, COMMAND_TIMEOUT_MS);
        this.piThinkingLevel = effort;
      }
      this.currentEffort = effort;
    } else {
      this.currentEffort = "";
    }

    this.checkCancellation();
    this.tools.clear();
    this.turnError = undefined;
    this.turnAborted = false;
    this.startMessage();

    const turn: ActiveTurn = { done: Promise.withResolvers<void>() };
    // Avoid unhandled rejection if the turn settles or disconnects before await below.
    turn.done.promise.catch(() => {});
    this.active = turn;
    try {
      const payload = promptForPi(blocks, this.commandSources);
      const accepted = await rpc.call(
        {
          type: "prompt",
          message: payload.message,
          ...(payload.images ? { images: payload.images } : {}),
        },
        PROMPT_ACCEPT_TIMEOUT_MS,
      );
      const disposition =
        accepted && typeof accepted === "object" && !Array.isArray(accepted)
          ? optionalString(object(accepted).disposition)
          : "";
      if (disposition === "handled") {
        this.settleActive();
      } else if (this.cancelled) {
        this.cancel();
      }
      await turn.done.promise;
    } finally {
      if (turn.cancelTimer) clearTimeout(turn.cancelTimer);
      this.active = undefined;
      this.cancelAllDialogs();
      if (this.rpc?.alive()) {
        try {
          const latest = object(await this.rpc.call({ type: "get_state" }, 5_000));
          const latestId = optionalString(latest.sessionId);
          const latestFile = optionalString(latest.sessionFile);
          const latestThinking = optionalString(latest.thinkingLevel);
          if (latestId) this.sessionId = latestId;
          if (latestFile) this.sessionFile = latestFile;
          if (latestThinking) this.piThinkingLevel = latestThinking;
        } catch {
          /* best-effort state refresh after turn */
        }
      }
      const persisted = Boolean(this.sessionFile && existsSync(this.sessionFile));
      this.hasHistory ||= persisted;
      this.persist(persisted);
    }
    return undefined;
  }

  private settleActive(error?: Error): void {
    const turn = this.active;
    if (!turn) return;
    if (turn.cancelTimer) {
      clearTimeout(turn.cancelTimer);
      turn.cancelTimer = undefined;
    }
    if (error) turn.done.reject(error);
    else turn.done.resolve();
  }

  private cancelAllDialogs(): void {
    if (this.pendingDialogs.size === 0) return;
    const ids = [...this.pendingDialogs.keys()];
    this.pendingDialogs.clear();
    if (!this.rpc?.alive()) return;
    for (const id of ids) {
      try {
        this.rpc.write({ type: "extension_ui_response", id, cancelled: true });
      } catch {
        /* process already closing */
      }
    }
  }

  cancel(): void {
    this.cancelled = true;
    this.cancelAllDialogs();
    const turn = this.active;
    if (!turn || !this.rpc?.alive()) return;
    if (!turn.cancelTimer) {
      turn.cancelTimer = setTimeout(() => {
        this.settleActive(new TurnCancelled());
        this.rpc?.close();
      }, CANCEL_FALLBACK_MS);
      turn.cancelTimer.unref();
    }
    try {
      this.rpc.write({ id: `pi-clear-${crypto.randomUUID()}`, type: "clear_queue" });
      this.rpc.write({ id: `pi-abort-${crypto.randomUUID()}`, type: "abort" });
    } catch {
      this.settleActive(new TurnCancelled());
    }
  }

  private handleEvent(record: ObjectValue): void {
    const type = optionalString(record.type);
    if (type === "thinking_level_changed") {
      const level = optionalString(record.level);
      if (level) {
        this.piThinkingLevel = level;
        const row = this.models.find((entry) => entry.model === this.currentModel);
        if (row?.supportedReasoningEfforts.some((entry) => entry.reasoningEffort === level)) {
          this.currentEffort = level;
        }
      }
      return;
    }
    if (!this.active) return;

    if (type === "message_start") {
      const msg = optionalObject(record.message);
      if (msg.role === "assistant") {
        this.startMessage();
      }
      return;
    }

    if (type === "message_update") {
      const ae = optionalObject(record.assistantMessageEvent);
      const aeType = optionalString(ae.type);
      const blockIndex =
        typeof ae.contentIndex === "number" && Number.isSafeInteger(ae.contentIndex)
          ? ae.contentIndex
          : 0;
      if (aeType === "text_delta") {
        const delta = optionalString(ae.delta);
        if (!delta) return;
        this.streamedTextBlocks.add(blockIndex);
        const existing = this.streamBlocks.get(blockIndex);
        const prevText = existing?.type === "text" ? optionalString(existing.text) : "";
        this.streamBlocks.set(blockIndex, { type: "text", text: `${prevText}${delta}` });
        this.emitStreamSnapshot(this.orderedStreamContent());
      } else if (aeType === "text_end") {
        const finalText = optionalString(ae.content);
        if (!finalText) return;
        const existing = this.streamBlocks.get(blockIndex);
        const prevText = existing?.type === "text" ? optionalString(existing.text) : "";
        if (!this.streamedTextBlocks.has(blockIndex) || finalText !== prevText) {
          this.streamedTextBlocks.add(blockIndex);
          this.streamBlocks.set(blockIndex, { type: "text", text: finalText });
          this.emitStreamSnapshot(this.orderedStreamContent());
        }
      } else if (aeType === "error") {
        const err = optionalObject(ae.error);
        const reason = optionalString(err.errorMessage) || optionalString(ae.reason);
        if (reason === "aborted" || err.stopReason === "aborted") {
          this.turnAborted = true;
        } else {
          this.turnError = reason || "Pi model turn failed";
        }
      }
      // thinking_start / thinking_delta / thinking_end stay private and are never emitted.
      return;
    }

    if (type === "message_end") {
      const msg = optionalObject(record.message);
      if (msg.role !== "assistant") return;
      const stopReason = optionalString(msg.stopReason);
      if (stopReason === "aborted") {
        this.turnAborted = true;
      } else if (stopReason === "error") {
        this.turnError = optionalString(msg.errorMessage) || "Pi model turn failed";
      } else if (stopReason === "stop" || stopReason === "toolUse" || stopReason === "length") {
        this.turnError = undefined;
        this.turnAborted = false;
      }
      if (Array.isArray(msg.content)) {
        const finalContent: ObjectValue[] = [];
        const finalIndices: number[] = [];

        for (let i = 0; i < msg.content.length; i++) {
          const block = optionalObject(msg.content[i]);
          const blockType = optionalString(block.type);
          if (blockType === "text") {
            const text = optionalString(block.text);
            if (!text) continue;
            this.streamedTextBlocks.add(i);
            finalContent.push({ type: "text", text });
            finalIndices.push(i);
          } else if (
            blockType &&
            ![
              "thinking",
              "redacted_thinking",
              "toolCall",
              "tool_call",
              "toolUse",
              "tool_use",
            ].includes(blockType)
          ) {
            finalContent.push(block);
            finalIndices.push(i);
          }
        }

        // Rebuild map from final authoritative blocks to match message_end strictly.
        this.streamBlocks.clear();
        for (let j = 0; j < finalIndices.length; j++) {
          const idx = finalIndices[j];
          const block = finalContent[j];
          if (idx !== undefined && block) this.streamBlocks.set(idx, block);
        }
        this.emitStreamSnapshot(finalContent, true);
      }
      return;
    }

    if (type === "tool_execution_start") {
      const id = optionalString(record.toolCallId);
      if (!id) return;
      const name = optionalString(record.toolName) || "tool";
      const args = record.args ?? {};
      if (this.content.length > 0) this.startMessage();
      this.tools.set(id, { toolCallId: id, title: name, rawInput: args });
      this.options.event({
        type: "tool/call",
        data: {
          callId: id,
          name,
          arguments: typeof args === "string" ? args : JSON.stringify(args),
        },
      });
      return;
    }

    if (type === "tool_execution_end") {
      const id = optionalString(record.toolCallId);
      if (!id) return;
      const isError = record.isError === true;
      const output = extractToolResultContent(record.result);
      const exitCode = extractToolExitCode(record.result);
      this.options.event({
        type: "tool/result",
        data: {
          message: {
            toolCallId: id,
            content: output,
            isError,
            ...(exitCode === undefined ? {} : { exitCode }),
          },
        },
      });
      return;
    }

    if (type === "auto_retry_end") {
      if (record.success === true) {
        this.turnError = undefined;
      } else if (record.success === false) {
        this.turnError = optionalString(record.finalError) || this.turnError || "Pi retry failed";
      }
      return;
    }

    if (type === "agent_end") {
      if (record.willRetry !== true && Array.isArray(record.messages)) {
        const lastAssistant = [...record.messages]
          .map(optionalObject)
          .reverse()
          .find((entry) => entry.role === "assistant");
        if (lastAssistant) {
          const stopReason = optionalString(lastAssistant.stopReason);
          if (stopReason === "aborted") {
            this.turnAborted = true;
          } else if (stopReason === "error") {
            this.turnError =
              optionalString(lastAssistant.errorMessage) ||
              this.turnError ||
              "Pi model turn failed";
          } else if (stopReason === "stop" || stopReason === "length") {
            this.turnError = undefined;
            this.turnAborted = false;
          }
        }
      }
      return;
    }

    if (type === "agent_settled") {
      if (record.aborted === true || this.cancelled || this.turnAborted) {
        this.settleActive(new TurnCancelled());
      } else if (this.turnError) {
        this.settleActive(new Error(this.turnError));
      } else {
        this.settleActive();
      }
    }
  }

  private handleUiRequest(record: ObjectValue): void {
    const id = optionalString(record.id);
    const method = optionalString(record.method);
    if (!id) return;
    if (method === "setTitle") {
      const nextTitle = optionalString(record.title).trim();
      const cwdBase = basename(this.options.cwd.replace(/[/\\]+$/, ""));
      if (
        nextTitle &&
        nextTitle.toLowerCase() !== "pi" &&
        nextTitle !== cwdBase &&
        !nextTitle.startsWith("pi - ")
      ) {
        this.options.event({ type: "session/title", data: { title: nextTitle } });
      }
      return;
    }
    if (method !== "confirm" && method !== "select" && method !== "input" && method !== "editor") {
      // Fire-and-forget UI notifications (notify, setStatus, setWidget, set_editor_text).
      return;
    }
    if (!this.active || this.cancelled) {
      if (this.rpc?.alive()) {
        try {
          this.rpc.write({ type: "extension_ui_response", id, cancelled: true });
        } catch {
          /* ignore */
        }
      }
      return;
    }

    const title = optionalString(record.title).trim();
    let toolCall: ObjectValue;
    const dialog: PendingDialog = { method };

    if (method === "confirm") {
      const message = optionalString(record.message);
      let structured: ObjectValue | undefined;
      if (message.trim().startsWith("{")) {
        try {
          const parsed = object(parse(message));
          if (typeof parsed.toolName === "string") structured = parsed;
        } catch {
          /* plain text confirmation */
        }
      }
      if (structured) {
        const callId = optionalString(structured.toolCallId) || id;
        const existing = this.tools.get(callId);
        toolCall = {
          ...existing,
          toolCallId: callId,
          title: optionalString(structured.toolName) || title || "tool",
          rawInput: structured.input ?? existing?.rawInput ?? {},
        };
      } else {
        toolCall = {
          toolCallId: id,
          title: title || "Confirm action",
          rawInput: message ? { justification: message } : {},
        };
      }
    } else if (method === "select") {
      const choices = Array.isArray(record.options) ? record.options.map(string) : [];
      dialog.options = choices;
      toolCall = {
        toolCallId: id,
        title: title || "Select option",
        rawInput: {
          options: choices,
          ...(choices.length > 0 ? { justification: choices.join(" / ") } : {}),
        },
      };
    } else {
      const prefill = optionalString(record.prefill);
      const placeholder = optionalString(record.placeholder);
      if (prefill) dialog.prefill = prefill;
      toolCall = {
        toolCallId: id,
        title: title || "Extension input",
        rawInput: {
          ...(placeholder ? { placeholder } : {}),
          ...(prefill ? { prefill } : {}),
        },
      };
    }

    this.pendingDialogs.set(id, dialog);
    this.options.permission(
      object(
        json({
          id,
          method: "extension_ui_request",
          params: { toolCall },
        }),
      ),
    );
  }

  async approve(request: ObjectValue, accepted: boolean): Promise<void> {
    const id = string(request.id);
    const dialog = this.pendingDialogs.get(id);
    check(dialog, "permission expired");
    this.pendingDialogs.delete(id);
    const rpc = this.rpc;
    check(rpc, "Pi runtime is closed");
    check(rpc.alive(), "Pi runtime is closed");

    if (dialog.method === "confirm") {
      rpc.write({ type: "extension_ui_response", id, confirmed: accepted });
      return;
    }
    if (dialog.method === "select") {
      if (!accepted || !dialog.options?.length) {
        rpc.write({ type: "extension_ui_response", id, cancelled: true });
        return;
      }
      const chosen =
        dialog.options.find((opt) => /^(allow|approve|yes|ok|continue|confirm)\b/i.test(opt)) ??
        dialog.options[0];
      rpc.write({ type: "extension_ui_response", id, value: chosen ?? "" });
      return;
    }
    if (!accepted) {
      rpc.write({ type: "extension_ui_response", id, cancelled: true });
      return;
    }
    rpc.write({ type: "extension_ui_response", id, value: dialog.prefill ?? "" });
  }

  private handleDisconnect(): void {
    this.pendingDialogs.clear();
    if (this.active) {
      this.settleActive(
        this.cancelled ? new TurnCancelled() : new Error("Pi runtime disconnected"),
      );
    }
  }

  close(): void {
    this.pendingDialogs.clear();
    if (this.active) {
      this.settleActive(new TurnCancelled());
    }
    this.rpc?.close();
    rmSync(this.tempDir, { recursive: true, force: true });
  }
}

function extractToolResultContent(result: Json | undefined): ObjectValue[] {
  if (typeof result === "string") {
    return result ? [{ type: "text", text: result }] : [];
  }
  const obj = optionalObject(result);
  if (Array.isArray(obj.content)) {
    const blocks: ObjectValue[] = [];
    for (const entry of obj.content) {
      const row = optionalObject(entry);
      if (row.type === "text" && typeof row.text === "string") {
        blocks.push({ type: "text", text: row.text });
      } else if (
        row.type === "image" &&
        typeof row.data === "string" &&
        typeof row.mimeType === "string"
      ) {
        blocks.push({ type: "image", data: row.data, mimeType: row.mimeType });
      } else if (Object.keys(row).length > 0) {
        blocks.push(row);
      }
    }
    return blocks;
  }
  return [];
}

function extractToolExitCode(result: Json | undefined): number | undefined {
  const obj = optionalObject(result);
  if (typeof obj.exitCode === "number") return obj.exitCode;
  const details = optionalObject(obj.details);
  if (typeof details.exitCode === "number") return details.exitCode;
  return undefined;
}
