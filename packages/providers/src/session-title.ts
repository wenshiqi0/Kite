import { closeSync, existsSync, fstatSync, openSync, readSync } from "node:fs";
import { join } from "node:path";
import {
  type Json,
  type Model,
  type ObjectValue,
  object,
  optionalString,
  type Provider,
  parse,
  type SessionRecord,
} from "@kite/protocol";
import { atomic, home, privateDir, readJson, same } from "@kite/runtime";
import { RpcProcess } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import {
  acceptSessionTitle,
  catalogRead,
  cleanProvisionalTitle,
  isTrivialSessionTitle,
  normalizedSessionTitle,
  stateDir,
} from "./catalog";
import { resolveHistorySource } from "./history-source";
import { clearCallerBinding } from "./kite-context";
import { historyRows } from "./managed-history";
import { sanitizedProxyEnv } from "./native/acp";

const TITLE_PROMPT = [
  "Generate one concise, specific conversation title in the same language as the user's message.",
  "Maximum 48 characters (aim for 6-24 characters for CJK or 3-7 words for English).",
  "Capture the concrete task or topic. No quotes, no markdown, no prefixes, no secrets, no raw paths or code.",
  "Do not call any tools. Output ONLY the single-line title text.",
].join(" ");

const MAX_HISTORY_SCAN_BYTES = 256 * 1024;
const MAX_EXCERPT_CHARS = 1200;
const TITLE_TIMEOUT_MS = 25_000;
const MAX_ATTEMPTS_PER_TURN = 3;
const RETRY_COOLDOWNS_MS = [0, 15_000, 60_000, 300_000];

const inFlightSessions = new Set<string>();

interface TitleJobState {
  attempts: number;
  lastAttemptMs: number;
  attemptTurn: number;
  generatedForTurn: number;
  retitleDone: boolean;
}

export interface TitleTurnContext {
  user: string;
  assistant: string;
  turnNumber: number;
  trivialPrompt: boolean;
}

export interface FallbackTitleGeneratorInput {
  provider: Provider;
  model?: string | undefined;
  route?: string | undefined;
  cwd: string;
  prompt: string;
  command?: string[] | undefined;
  signal?: AbortSignal | undefined;
}

export type FallbackTitleGenerator = (
  input: FallbackTitleGeneratorInput,
) => Promise<string | undefined>;

export interface FallbackTitleOptions {
  record?: SessionRecord | undefined;
  sessionId?: string | undefined;
  provider?: Provider | undefined;
  reference?: SessionRecord["reference"] | undefined;
  cwd?: string | null | undefined;
  historyFile?: string | undefined;
  models?: Model[] | undefined;
  command?: string[] | undefined;
  route?: string | undefined;
  signal?: AbortSignal | undefined;
  generator?: FallbackTitleGenerator | undefined;
  nowMs?: (() => number) | undefined;
  cooldownsMs?: number[] | undefined;
}

function titleJobsDir(): string {
  return privateDir(join(stateDir(), "title-jobs"));
}

function titleJobPath(sessionId: string): string {
  return join(titleJobsDir(), `${sessionId}.json`);
}

function readJobState(sessionId: string): TitleJobState {
  const path = titleJobPath(sessionId);
  if (!existsSync(path)) {
    return {
      attempts: 0,
      lastAttemptMs: 0,
      attemptTurn: 0,
      generatedForTurn: 0,
      retitleDone: false,
    };
  }
  try {
    const raw = object(readJson(path, 16 * 1024));
    return {
      attempts:
        typeof raw.attempts === "number" && Number.isFinite(raw.attempts) ? raw.attempts : 0,
      lastAttemptMs:
        typeof raw.lastAttemptMs === "number" && Number.isFinite(raw.lastAttemptMs)
          ? raw.lastAttemptMs
          : 0,
      attemptTurn:
        typeof raw.attemptTurn === "number" && Number.isFinite(raw.attemptTurn)
          ? raw.attemptTurn
          : 0,
      generatedForTurn:
        typeof raw.generatedForTurn === "number" && Number.isFinite(raw.generatedForTurn)
          ? raw.generatedForTurn
          : 0,
      retitleDone: raw.retitleDone === true,
    };
  } catch {
    return {
      attempts: 0,
      lastAttemptMs: 0,
      attemptTurn: 0,
      generatedForTurn: 0,
      retitleDone: false,
    };
  }
}

function writeJobState(sessionId: string, state: TitleJobState): void {
  try {
    atomic(titleJobPath(sessionId), state);
  } catch {
    /* best-effort persistence; never fail caller */
  }
}

function redactExcerpt(text: string): string {
  return text
    .replace(/<kite_attachments>[\s\S]*?<\/kite_attachments>/gi, " ")
    .replace(/<skill>[\s\S]*?<\/skill>/gi, " ")
    .replace(/```[\s\S]*?```/g, " [code] ")
    .replace(/\bBearer\s+[A-Za-z0-9._~+/=-]{8,}/gi, "Bearer [redacted]")
    .replace(/\b(?:sk|ghp|gho|ghu|ghs|ghr|AKIA)[A-Za-z0-9_-]{12,}\b/g, "[redacted]")
    .replace(/\s+/g, " ")
    .trim();
}

function clipExcerpt(text: string, maxChars = MAX_EXCERPT_CHARS): string {
  const cleaned = redactExcerpt(text);
  const chars = Array.from(cleaned);
  return chars.length <= maxChars ? cleaned : `${chars.slice(0, maxChars).join("").trimEnd()}…`;
}

function extractMessageText(content: Json | undefined): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const parts: string[] = [];
  for (const entry of content) {
    if (typeof entry === "string") {
      parts.push(entry);
      continue;
    }
    const block = optionalObject(entry);
    const type = optionalString(block.type);
    if (type === "text" || type === "input_text" || type === "output_text") {
      const t = optionalString(block.text);
      if (t) parts.push(t);
    }
  }
  return parts.join("\n").trim();
}

/** Extract the first up-to-2 completed (user, assistant) turns from a history JSONL file. */
export function extractTitleContext(file: string, provider: string): TitleTurnContext | undefined {
  if (!existsSync(file)) return undefined;
  let text = "";
  const fd = openSync(file, "r");
  try {
    const info = fstatSync(fd);
    if (!info.isFile() || info.size <= 0) return undefined;
    const len = Math.min(info.size, MAX_HISTORY_SCAN_BYTES);
    const buf = Buffer.alloc(len);
    const n = readSync(fd, buf, 0, len, 0);
    text = buf.subarray(0, n).toString("utf8");
  } finally {
    closeSync(fd);
  }
  const lines = text.split("\n");
  if (!text.endsWith("\n")) lines.pop();

  const turns: Array<{ user: string; assistant: string }> = [];
  let currentUser = "";
  let currentAssistant = "";
  const pushTurn = () => {
    if (currentUser && currentAssistant) {
      turns.push({ user: currentUser, assistant: currentAssistant });
    }
    currentUser = "";
    currentAssistant = "";
  };

  const handleMessage = (role: "user" | "assistant", rawText: string) => {
    const trimmed = rawText.trim();
    if (!trimmed) return;
    if (
      role === "user" &&
      (trimmed.startsWith("<environment_context>") ||
        trimmed.startsWith("<turn_aborted>") ||
        trimmed.includes("<send_user_message_question_reply>"))
    )
      return;
    if (role === "user") {
      if (currentAssistant) pushTurn();
      currentUser = currentUser ? `${currentUser}\n${trimmed}` : trimmed;
    } else if (currentUser) {
      currentAssistant = currentAssistant ? `${currentAssistant}\n${trimmed}` : trimmed;
    }
  };

  if (provider === "claude") {
    for (const line of lines) {
      if (!line.trim()) continue;
      let row: ObjectValue;
      try {
        row = object(parse(line));
      } catch {
        continue;
      }
      if (row.type !== "user" && row.type !== "assistant") continue;
      const msg = optionalObject(row.message);
      const body = extractMessageText(msg.content);
      if (body) handleMessage(row.type, body);
      if (turns.length >= 2) break;
    }
  } else {
    const managed = provider !== "codex";
    for (const row of historyRows(lines, managed)) {
      if (row.type !== "response_item") continue;
      const payload = optionalObject(row.payload);
      if (payload.type !== "message") continue;
      if (payload.phase === "analysis" || payload.channel === "analysis") continue;
      const role = payload.role;
      if (role !== "user" && role !== "assistant") continue;
      const body = extractMessageText(payload.content);
      if (body) handleMessage(role, body);
      if (turns.length >= 2) break;
    }
  }
  pushTurn();

  const first = turns[0];
  if (!first) return undefined;
  const firstProvisional = cleanProvisionalTitle(first.user);
  const firstTrivial = isTrivialSessionTitle(firstProvisional);
  if (firstTrivial && turns[1]) {
    const second = turns[1];
    return {
      user: clipExcerpt(second.user),
      assistant: clipExcerpt(second.assistant),
      turnNumber: 2,
      trivialPrompt: false,
    };
  }
  return {
    user: clipExcerpt(first.user),
    assistant: clipExcerpt(first.assistant),
    turnNumber: 1,
    trivialPrompt: firstTrivial,
  };
}

export function buildTitlePrompt(context: Pick<TitleTurnContext, "user" | "assistant">): string {
  return [
    TITLE_PROMPT,
    "",
    "User:",
    clipExcerpt(context.user),
    "",
    "Assistant:",
    clipExcerpt(context.assistant),
  ].join("\n");
}

function modelSizeRank(model: Model): number {
  const text = `${model.model} ${model.displayName}`.toLowerCase();
  if (/\b(?:nano|lite|micro)\b/.test(text)) return 1;
  if (/\b(?:flash|mini|haiku)\b/.test(text)) return 2;
  if (/\b(?:fast|small|spark)\b/.test(text)) return 3;
  return model.isDefault ? 4 : 5;
}

export function pickSmallestModel(
  models: Model[] | undefined,
  provider: Provider,
): string | undefined {
  const visible = (models ?? []).filter((entry) => !entry.hidden && entry.model);
  if (visible.length > 0) {
    const sorted = [...visible].sort((a, b) => modelSizeRank(a) - modelSizeRank(b));
    return sorted[0]?.model;
  }
  if (provider === "claude") return "haiku";
  return undefined;
}

function titleEnv(): NodeJS.ProcessEnv {
  const env = sanitizedProxyEnv(process.env);
  clearCallerBinding(env);
  env.KITE_DISABLE_MCP_INJECTION = "1";
  env.KITE_DISABLE_KNOWLEDGE_MCP = "1";
  return env;
}

async function runCliTitleCommand(
  command: string[],
  cwd: string,
  stdinText: string | undefined,
  signal?: AbortSignal,
): Promise<string | undefined> {
  const env = titleEnv();
  const child = Bun.spawn(command, {
    cwd,
    env,
    stdin: stdinText === undefined ? "ignore" : "pipe",
    stdout: "pipe",
    stderr: "ignore",
  });
  let timedOut = false;
  const abort = () => {
    try {
      child.kill();
    } catch {
      /* already exited */
    }
  };
  if (signal?.aborted) {
    abort();
    return undefined;
  }
  signal?.addEventListener("abort", abort, { once: true });
  const timer = setTimeout(() => {
    timedOut = true;
    abort();
  }, TITLE_TIMEOUT_MS);
  timer.unref();
  try {
    if (stdinText !== undefined && child.stdin) {
      child.stdin.write(stdinText);
      child.stdin.end();
    }
    const [stdout, code] = await Promise.all([new Response(child.stdout).text(), child.exited]);
    if (timedOut || signal?.aborted || code !== 0) return undefined;
    const firstLine =
      stdout
        .split(/\r?\n/)
        .map((line) => line.trim())
        .find((line) => line.length > 0) ?? "";
    return normalizedSessionTitle(firstLine);
  } catch {
    return undefined;
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", abort);
  }
}

async function runEphemeralAcpTitle(
  command: string[],
  cwd: string,
  prompt: string,
  model: string | undefined,
  signal?: AbortSignal,
): Promise<string | undefined> {
  let reply = "";
  let sessionId = "";
  const rpc = new RpcProcess(
    command,
    cwd,
    (msg) => {
      if (msg.method !== "session/update") return;
      const params = optionalObject(msg.params);
      if (sessionId && params.sessionId !== sessionId) return;
      const update = optionalObject(params.update);
      if (update.sessionUpdate === "agent_message_chunk") {
        const content = optionalObject(update.content);
        if (content.type === "text" && typeof content.text === "string") {
          reply += content.text;
        }
      }
    },
    (req) => {
      // Out-of-band title generation is strictly tool-less: decline any permission request.
      if (req.id !== undefined) {
        rpc.write({ id: req.id, result: { outcome: { outcome: "cancelled" } } });
      }
    },
    titleEnv(),
  );
  const abort = () => {
    try {
      rpc.close();
    } catch {
      /* ignore */
    }
  };
  if (signal?.aborted) {
    abort();
    return undefined;
  }
  signal?.addEventListener("abort", abort, { once: true });
  try {
    await rpc.call(
      "initialize",
      {
        protocolVersion: 1,
        clientInfo: { name: "kite-title", version: "1" },
        clientCapabilities: {},
      },
      10_000,
    );
    const created = object(await rpc.call("session/new", { cwd, mcpServers: [] }, 10_000));
    sessionId = optionalString(created.sessionId);
    if (!sessionId) return undefined;
    if (model) {
      await rpc
        .call("session/set_config_option", { sessionId, configId: "model", value: model }, 5_000)
        .catch(() => {});
    }
    await rpc.call(
      "session/prompt",
      { sessionId, prompt: [{ type: "text", text: prompt }] },
      TITLE_TIMEOUT_MS,
    );
    await rpc.call("session/close", { sessionId }, 1_500).catch(() => {});
    return normalizedSessionTitle(reply);
  } catch {
    return undefined;
  } finally {
    signal?.removeEventListener("abort", abort);
    rpc.close();
  }
}

function isScriptRuntime(bin: string): boolean {
  const lower = bin.toLowerCase();
  return (
    lower.endsWith("/bun") ||
    lower === "bun" ||
    lower.endsWith("/node") ||
    lower === "node" ||
    lower.endsWith("/sh") ||
    lower === "sh"
  );
}

function resolveBinary(name: string, fallbackLocal?: string): string | null {
  const found = Bun.which(name, { PATH: process.env.PATH ?? "" });
  if (found) return found;
  if (fallbackLocal && existsSync(fallbackLocal)) return fallbackLocal;
  return null;
}

export async function defaultFallbackTitleGenerator(
  input: FallbackTitleGeneratorInput,
): Promise<string | undefined> {
  const cwd = input.cwd && existsSync(input.cwd) ? input.cwd : home();
  const custom = process.env.KITE_TITLE_GENERATOR_COMMAND?.trim();
  if (custom) {
    try {
      const parsed = parse(custom);
      if (
        Array.isArray(parsed) &&
        parsed.length > 0 &&
        parsed.every((v) => typeof v === "string")
      ) {
        return await runCliTitleCommand(
          parsed as string[],
          cwd,
          JSON.stringify({
            provider: input.provider,
            model: input.model ?? "",
            cwd,
            prompt: input.prompt,
          }),
          input.signal,
        );
      }
    } catch {
      return undefined;
    }
  }

  switch (input.provider) {
    case "codex": {
      const bin = resolveBinary("codex");
      if (!bin) return undefined;
      return runCliTitleCommand(
        [
          bin,
          "exec",
          "--ephemeral",
          "--skip-git-repo-check",
          "--sandbox",
          "read-only",
          "--web-search",
          "disabled",
          "--no-subagents",
          "--no-read-memories",
          "--effort",
          "low",
          "--reasoning-summary",
          "none",
          "--color",
          "never",
          "-c",
          "check_for_update_on_startup=false",
          ...(input.model ? ["-m", input.model] : []),
          "-",
        ],
        cwd,
        input.prompt,
        input.signal,
      );
    }
    case "claude": {
      const bin = resolveBinary("claude");
      if (!bin) return undefined;
      return runCliTitleCommand(
        [
          bin,
          "-p",
          "--no-session-persistence",
          "--tools",
          "",
          "--output-format",
          "text",
          ...(input.model ? ["--model", input.model] : []),
        ],
        cwd,
        input.prompt,
        input.signal,
      );
    }
    case "antigravity": {
      if (input.command?.length && isScriptRuntime(input.command[0] ?? "")) {
        return runEphemeralAcpTitle(input.command, cwd, input.prompt, input.model, input.signal);
      }
      const bin = input.command?.[0] || resolveBinary("agy", join(home(), ".local/bin/agy"));
      if (!bin) return undefined;
      return runCliTitleCommand(
        [
          bin,
          "-p",
          "--disable-slash-commands",
          "--output-format",
          "text",
          "--print-timeout",
          "25s",
          "--effort",
          "none",
          "--mode",
          "plan",
          ...(input.model ? ["--model", input.model] : []),
          input.prompt,
        ],
        cwd,
        undefined,
        input.signal,
      );
    }
    case "pi": {
      const base: string[] = [];
      if (input.command?.length) {
        for (let i = 0; i < input.command.length; i++) {
          const arg = input.command[i] ?? "";
          if (arg === "--mode" && input.command[i + 1] === "rpc") {
            i++;
            continue;
          }
          if (arg === "--mode=rpc") continue;
          base.push(arg);
        }
      } else {
        const bin = resolveBinary("pi", join(home(), ".local/bin/pi"));
        if (!bin) return undefined;
        base.push(bin);
      }
      let model = input.model;
      let route = input.route;
      if (model && model.includes("/")) {
        const slash = model.indexOf("/");
        route = model.slice(0, slash);
        model = model.slice(slash + 1);
      }
      return runCliTitleCommand(
        [
          ...base,
          "-p",
          "--no-session",
          "--no-tools",
          ...(route ? ["--provider", route] : []),
          ...(model ? ["--model", model] : []),
          input.prompt,
        ],
        cwd,
        undefined,
        input.signal,
      );
    }
    case "ply":
    case "dsh": {
      if (!input.command?.length) return undefined;
      return runEphemeralAcpTitle(input.command, cwd, input.prompt, input.model, input.signal);
    }
  }
}

/**
 * Guaranteed host fallback title job:
 * Runs one hidden, tool-less, smallest-model title request after turn 1 completes
 * while `automatic_title === true` (and allows one retitle when the provisional
 * title was trivial <= 4 graphemes). Never writes to history, never bumps
 * `updated_ms`, never surfaces errors, and enforces bounded retries + cooldowns.
 */
export async function maybeGenerateFallbackTitle(options: FallbackTitleOptions): Promise<boolean> {
  if (process.env.KITE_DISABLE_FALLBACK_TITLE === "1") return false;
  try {
    const id = options.record?.id ?? options.sessionId;
    if (!id) return false;
    if (inFlightSessions.has(id)) return false;

    const currentCatalog = await catalogRead();
    const record = currentCatalog.sessions.find((row) => row.id === id);
    if (!record || record.archived || record.automatic_title !== true) return false;
    const reference = options.reference ?? record.reference;
    if (!reference || !same(record.reference, reference)) return false;

    let historyFile = options.historyFile;
    if (!historyFile && (reference.kind === "id" || reference.kind === "path")) {
      const resolved = await resolveHistorySource({
        provider: record.provider,
        kind: reference.kind,
        value: reference.value,
        cwd: options.cwd ?? record.cwd,
        includeArchived: false,
        allowNativeFallback: true,
      });
      historyFile = resolved?.file;
    }
    if (!historyFile) return false;

    const context = extractTitleContext(historyFile, record.provider);
    if (!context) return false;

    const now = options.nowMs ? options.nowMs() : Date.now();
    const cooldowns = options.cooldownsMs ?? RETRY_COOLDOWNS_MS;
    const job = readJobState(id);

    if (job.retitleDone) return false;
    if (job.generatedForTurn >= context.turnNumber) return false;
    if (job.attemptTurn === context.turnNumber) {
      if (job.attempts >= MAX_ATTEMPTS_PER_TURN) return false;
      const waitMs = cooldowns[Math.min(job.attempts, cooldowns.length - 1)] ?? 300_000;
      if (now - job.lastAttemptMs < waitMs) return false;
    }

    const nextAttempts = job.attemptTurn === context.turnNumber ? job.attempts + 1 : 1;
    writeJobState(id, {
      ...job,
      attempts: nextAttempts,
      attemptTurn: context.turnNumber,
      lastAttemptMs: now,
    });

    inFlightSessions.add(id);
    try {
      const generator = options.generator ?? defaultFallbackTitleGenerator;
      const model = pickSmallestModel(options.models, record.provider);
      const prompt = buildTitlePrompt(context);
      const rawTitle = await generator({
        provider: record.provider,
        model,
        route: options.route,
        cwd: options.cwd || record.cwd || home(),
        prompt,
        command: options.command,
        signal: options.signal,
      });
      const title = normalizedSessionTitle(rawTitle);
      if (!title) return false;

      // Allow one retitle after a trivial (<= 4 grapheme) turn 1 prompt; lock otherwise.
      const keepAutomatic =
        context.turnNumber === 1 &&
        context.trivialPrompt &&
        isTrivialSessionTitle(record.title || cleanProvisionalTitle(context.user));
      const accepted = await acceptSessionTitle(id, reference, title, { keepAutomatic });
      if (accepted) {
        writeJobState(id, {
          attempts: 0,
          attemptTurn: context.turnNumber,
          lastAttemptMs: now,
          generatedForTurn: context.turnNumber,
          retitleDone: !keepAutomatic,
        });
      }
      return accepted;
    } finally {
      inFlightSessions.delete(id);
    }
  } catch {
    // Fallback title failure must never surface as an error.
    return false;
  }
}
