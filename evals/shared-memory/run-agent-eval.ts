#!/usr/bin/env bun
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir, tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { kiteSystemPrompt } from "../../packages/providers/src/kite-context.ts";
import {
  type AuditEvent,
  extractKnowledgeIdMarker,
  type SeedDoc,
  type StoredDoc,
  startMockOutlineServer,
} from "./mock-outline.ts";

type Variant = "none" | "v1" | "v2";
type ProviderName = "codex" | "antigravity";

interface WriteCase {
  id: string;
  category: string;
  project: string;
  repoFiles: Record<string, string>;
  seedDocs: SeedDoc[];
  prompt: string;
  expectedActions: string[];
  targetExistingId?: string;
  expectedKind?: string;
  requiredKeywords: string[];
  forbiddenPatterns: string[];
}

interface AssertionSpec {
  label: string;
  pattern: string;
}

interface E2eCase {
  id: string;
  project: string;
  repoFiles: Record<string, string>;
  seedDocs: SeedDoc[];
  skipSessionA?: boolean;
  sessionAPrompt?: string;
  sessionBPrompt: string;
  requiredAssertions: AssertionSpec[];
  forbiddenAssertions: AssertionSpec[];
}

interface AgentTurnResult {
  finalText: string;
  toolCalls: string[];
  mcpToolCalls: string[];
  elapsedMs: number;
  exitCode: number;
  stderr: string;
  usage: { inputTokens: number; outputTokens: number };
}

interface WriteCaseOutcome {
  caseId: string;
  category: string;
  variant: Variant;
  inferredAction: string;
  actionMatch: boolean;
  abstentionCorrect: boolean | null;
  noNestedMetadataHeader: boolean;
  hasUtcUpdatedAt: boolean;
  noRelativeDateWords: boolean;
  codeRefsValid: boolean;
  publishedSearchable: boolean;
  bodyBytes: number;
  keywordCoverage: number;
  elapsedMs: number;
  mcpToolCalls: string[];
  writtenTitle: string;
  writtenText: string;
  finalReply: string;
  error?: string;
}

interface JudgeResult {
  caseId: string;
  blindOrder: "v1_first" | "v2_first";
  winner: "v1" | "v2" | "tie";
  v1Scores: {
    signal_density: number;
    trigger_quality: number;
    atomicity_hygiene: number;
    evidence_grounding: number;
    avg: number;
  };
  v2Scores: {
    signal_density: number;
    trigger_quality: number;
    atomicity_hygiene: number;
    evidence_grounding: number;
    avg: number;
  };
  rationale: string;
}

interface E2eCaseOutcome {
  caseId: string;
  variant: Variant;
  passed: boolean;
  requiredHits: number;
  requiredTotal: number;
  poisoned: boolean;
  proactiveMcpRecall: boolean;
  sessionBToolCalls: number;
  sessionBElapsedMs: number;
  sessionBReply: string;
  missingLabels: string[];
  poisonLabels: string[];
  error?: string;
}

const EVAL_DIR = dirname(Bun.fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(EVAL_DIR, "../..");

const V1_SYSTEM_PROMPT = [
  "You are running inside a Kite-managed session on this host.",
  "- Host and desktop operations: Use Kite (`kite docs`, `kite status`, `kite sessions`, `kite desktop`, or the `kite_*` MCP tools) for host queries and configured Linux X11 desktop control.",
].join("\n");

const RELATIVE_DATE_RE = /(昨天|前天|刚才|刚刚|上周|本周|yesterday|last week)/i;

function parseArgs(): {
  suite: "write" | "e2e" | "all";
  provider: ProviderName;
  variants: Variant[];
  model: string;
  effort: string;
  casesFilter: Set<string> | null;
  concurrency: number;
  timeoutMs: number;
  judge: boolean;
  codexBin?: string;
  agyBin?: string;
  kiteSetupBin?: string;
} {
  const args = process.argv.slice(2);
  let suite: "write" | "e2e" | "all" = "write";
  let provider: ProviderName = "codex";
  let variantsRaw = "";
  let model = "";
  let effort = "";
  let casesFilter: Set<string> | null = null;
  let concurrency = 3;
  let timeoutMs = 120_000;
  let judge = false;
  let codexBin: string | undefined;
  let agyBin: string | undefined;
  let kiteSetupBin: string | undefined;

  for (let i = 0; i < args.length; i++) {
    const a = args[i] ?? "";
    const next = (): string => {
      i++;
      return args[i] ?? "";
    };
    if (a === "--suite") suite = next() as "write" | "e2e" | "all";
    else if (a === "--provider") provider = next() as ProviderName;
    else if (a === "--variants") variantsRaw = next();
    else if (a === "--model") model = next();
    else if (a === "--effort") effort = next();
    else if (a === "--cases")
      casesFilter = new Set(
        next()
          .split(",")
          .map((s) => s.trim())
          .filter(Boolean),
      );
    else if (a === "--concurrency") concurrency = Math.max(1, Number(next() || 3));
    else if (a === "--timeout-ms") timeoutMs = Math.max(10_000, Number(next() || 120_000));
    else if (a === "--judge") judge = true;
    else if (a === "--codex-bin") codexBin = next();
    else if (a === "--agy-bin") agyBin = next();
    else if (a === "--kite-setup") kiteSetupBin = next();
  }

  const defaultVariants: Variant[] = suite === "e2e" ? ["none", "v1", "v2"] : ["v1", "v2"];
  const variants = variantsRaw
    ? (variantsRaw
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean) as Variant[])
    : defaultVariants;
  if (!model) model = provider === "codex" ? "gpt-6.2-sol" : "gemini-4-neon";
  if (!effort) effort = provider === "codex" ? "medium" : "xhigh";

  return {
    suite,
    provider,
    variants,
    model,
    effort,
    casesFilter,
    concurrency,
    timeoutMs,
    judge,
    ...(codexBin ? { codexBin } : {}),
    ...(agyBin ? { agyBin } : {}),
    ...(kiteSetupBin ? { kiteSetupBin } : {}),
  };
}

function resolveCodexBin(explicit?: string): string {
  if (explicit && existsSync(explicit)) return explicit;
  const fromEnv = process.env.KITE_EVAL_CODEX_BIN?.trim();
  if (fromEnv && existsSync(fromEnv)) return fromEnv;
  const fromPath = Bun.which("codex");
  if (fromPath) return fromPath;
  const home = homedir();
  const candidates = [
    join(home, ".local/lib/kite/macos/codex/node_modules/.bin/codex"),
    join(home, ".local/bin/codex"),
    "/opt/homebrew/bin/codex",
    "/usr/local/bin/codex",
  ];
  const nvmRoot = join(home, ".nvm/versions/node");
  if (existsSync(nvmRoot)) {
    for (const ver of readdirSync(nvmRoot).sort().reverse()) {
      candidates.push(join(nvmRoot, ver, "bin/codex"));
    }
  }
  for (const c of candidates) {
    if (existsSync(c)) return c;
  }
  throw new Error("codex CLI not found; pass --codex-bin /path/to/codex");
}

function resolveAgyBin(explicit?: string): string {
  if (explicit && existsSync(explicit)) return explicit;
  const fromEnv = process.env.KITE_EVAL_AGY_BIN?.trim();
  if (fromEnv && existsSync(fromEnv)) return fromEnv;
  const fromPath = Bun.which("agy");
  if (fromPath) return fromPath;
  const local = join(homedir(), ".local/bin/agy");
  if (existsSync(local)) return local;
  throw new Error(
    "agy CLI not found on this host (only Antigravity.app GUI / agentapi detected); pass --agy-bin /path/to/agy or run on a host with `agy` CLI installed",
  );
}

function resolveKiteSetupBin(explicit?: string): string {
  if (explicit && existsSync(explicit)) return resolve(explicit);
  for (const c of [
    join(REPO_ROOT, "target/debug/kite-setup"),
    join(REPO_ROOT, "target/release/kite-setup"),
    join(homedir(), ".local/bin/kite-setup"),
  ]) {
    if (existsSync(c)) return c;
  }
  throw new Error("kite-setup binary not found; run `cargo build -p kite-setup --locked` first");
}

function buildKnowledgeMcpSpec(
  variant: Variant,
  kiteSetupBin: string,
  cfgPath: string,
  cachePath: string,
  idemPath: string,
): { command: string; args: string[] } | null {
  if (variant === "none") return null;
  if (variant === "v1") {
    return {
      command: process.execPath,
      args: [join(EVAL_DIR, "v1-mcp.ts"), "--config", cfgPath],
    };
  }
  return {
    command: kiteSetupBin,
    args: ["outline", "mcp", "--config", cfgPath, "--cache", cachePath, "--idempotency", idemPath],
  };
}

async function syncV2Index(
  kiteSetupBin: string,
  cfgPath: string,
  cachePath: string,
): Promise<void> {
  const proc = Bun.spawn(
    [kiteSetupBin, "outline", "sync-index", "--config", cfgPath, "--cache", cachePath],
    { stdout: "pipe", stderr: "pipe" },
  );
  const [stderr, exitCode] = await Promise.all([new Response(proc.stderr).text(), proc.exited]);
  if (exitCode !== 0) {
    throw new Error(`sync-index failed: ${stderr}`);
  }
}

function buildSystemPrompt(variant: Variant, cwd: string, cachePath: string): string {
  if (variant === "v2") {
    return kiteSystemPrompt({
      cwd,
      env: { KITE_KNOWLEDGE_INDEX_PATH: cachePath },
    });
  }
  return V1_SYSTEM_PROMPT;
}

async function runCodexTurn(options: {
  codexBin: string;
  cwd: string;
  model: string;
  effort: string;
  systemPrompt: string;
  mcp: { command: string; args: string[] } | null;
  prompt: string;
  timeoutMs: number;
}): Promise<AgentTurnResult> {
  const args = [
    "exec",
    "--ignore-user-config",
    "--ignore-rules",
    "--ephemeral",
    "--skip-git-repo-check",
    "-s",
    "read-only",
    "-c",
    'approval_policy="never"',
    "--json",
    "-C",
    options.cwd,
    "-m",
    options.model,
    "-c",
    `model_reasoning_effort=${JSON.stringify(options.effort)}`,
    "-c",
    `developer_instructions=${JSON.stringify(options.systemPrompt)}`,
  ];
  if (options.mcp) {
    args.push(
      "-c",
      `mcp_servers.knowledge.command=${JSON.stringify(options.mcp.command)}`,
      "-c",
      `mcp_servers.knowledge.args=${JSON.stringify(options.mcp.args)}`,
    );
    for (const toolName of ["list_index", "search", "read", "submit", "deprecate"]) {
      args.push("-c", `mcp_servers.knowledge.tools.${toolName}.approval_mode="approve"`);
    }
  }
  args.push(options.prompt);

  const started = Date.now();
  const proc = Bun.spawn([options.codexBin, ...args], {
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    proc.kill();
  }, options.timeoutMs);

  const [stdout, stderr, exitCode] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  clearTimeout(timer);
  const elapsedMs = Date.now() - started;

  let finalText = "";
  const toolCalls: string[] = [];
  const mcpToolCalls: string[] = [];
  let inputTokens = 0;
  let outputTokens = 0;

  for (const rawLine of stdout.split("\n")) {
    const line = rawLine.trim();
    if (!line.startsWith("{")) continue;
    let ev: Record<string, unknown>;
    try {
      ev = JSON.parse(line) as Record<string, unknown>;
    } catch {
      continue;
    }
    const type = String(ev.type ?? "");
    if (type === "turn.completed" && ev.usage && typeof ev.usage === "object") {
      const u = ev.usage as Record<string, unknown>;
      inputTokens += Number(u.input_tokens ?? 0);
      outputTokens += Number(u.output_tokens ?? 0);
    }
    if (
      (type === "item.completed" || type === "item.started") &&
      ev.item &&
      typeof ev.item === "object"
    ) {
      const item = ev.item as Record<string, unknown>;
      const itemType = String(item.type ?? "");
      if (
        type === "item.completed" &&
        itemType === "agent_message" &&
        typeof item.text === "string"
      ) {
        finalText = item.text;
      }
      if (type === "item.completed" && itemType === "mcp_tool_call") {
        const srv = String(item.server ?? "");
        const tool = String(item.tool ?? "");
        const label = srv ? `${srv}.${tool}` : tool;
        toolCalls.push(label);
        if (srv === "knowledge") mcpToolCalls.push(tool);
      } else if (type === "item.completed" && itemType === "command_execution") {
        toolCalls.push("shell");
      }
    }
  }

  return {
    finalText,
    toolCalls,
    mcpToolCalls,
    elapsedMs,
    exitCode: timedOut ? 124 : exitCode,
    stderr: timedOut ? `timed out after ${options.timeoutMs}ms\n${stderr}` : stderr,
    usage: { inputTokens, outputTokens },
  };
}

async function runAntigravityTurn(options: {
  agyBin: string;
  cwd: string;
  model: string;
  effort: string;
  systemPrompt: string;
  mcp: { command: string; args: string[] } | null;
  prompt: string;
  timeoutMs: number;
}): Promise<AgentTurnResult> {
  const started = Date.now();
  const proc = Bun.spawn([options.agyBin, "acp", "--dangerously-skip-permissions"], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
  });
  let nextId = 1;
  const pending = new Map<
    number,
    { resolve: (v: Record<string, unknown>) => void; reject: (e: Error) => void }
  >();
  let assistantText = "";
  const toolCalls: string[] = [];
  const mcpToolCalls: string[] = [];

  const reader = proc.stdout.getReader();
  const decoder = new TextDecoder();
  let buf = "";
  const pump = (async () => {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      buf += decoder.decode(value, { stream: true });
      for (;;) {
        const nl = buf.indexOf("\n");
        if (nl === -1) break;
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line.startsWith("{")) continue;
        let msg: Record<string, unknown>;
        try {
          msg = JSON.parse(line) as Record<string, unknown>;
        } catch {
          continue;
        }
        if (typeof msg.id === "number") {
          const p = pending.get(msg.id);
          if (p) {
            pending.delete(msg.id);
            if (msg.error) p.reject(new Error(JSON.stringify(msg.error)));
            else p.resolve((msg.result as Record<string, unknown>) ?? {});
          }
        } else if (
          msg.method === "session/update" &&
          msg.params &&
          typeof msg.params === "object"
        ) {
          const u = ((msg.params as Record<string, unknown>).update ?? {}) as Record<
            string,
            unknown
          >;
          const su = String(u.sessionUpdate ?? "");
          if (su === "agent_message_chunk" && u.content && typeof u.content === "object") {
            const c = u.content as Record<string, unknown>;
            if (c.type === "text" && typeof c.text === "string") assistantText += c.text;
          } else if (su === "tool_call") {
            const title = String(u.title ?? u.name ?? "tool");
            toolCalls.push(title);
            if (title.toLowerCase().includes("knowledge")) mcpToolCalls.push(title);
          }
        }
      }
    }
  })();

  const rpcCall = (
    method: string,
    params: Record<string, unknown>,
  ): Promise<Record<string, unknown>> => {
    const id = nextId++;
    const p = new Promise<Record<string, unknown>>((resolveP, rejectP) => {
      pending.set(id, { resolve: resolveP, reject: rejectP });
    });
    proc.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    void proc.stdin.flush();
    return p;
  };

  let exitCode = 0;
  let stderr = "";
  const timer = setTimeout(() => proc.kill(), options.timeoutMs);
  try {
    const init = await rpcCall("initialize", {
      protocolVersion: 1,
      clientInfo: { name: "kite-memory-eval", version: "1.0.0" },
      clientCapabilities: {},
    });
    const caps = (init.agentCapabilities ?? {}) as Record<string, unknown>;
    const agMeta = ((caps._meta as Record<string, unknown> | undefined)?.antigravity ??
      {}) as Record<string, unknown>;
    const supportsAppend =
      ((agMeta.systemPrompt as Record<string, unknown> | undefined)?.append ?? false) === true;
    const session = await rpcCall("session/new", {
      cwd: options.cwd,
      mcpServers: options.mcp
        ? [{ name: "knowledge", command: options.mcp.command, args: options.mcp.args, env: [] }]
        : [],
      ...(supportsAppend
        ? { _meta: { antigravity: { systemPrompt: { append: options.systemPrompt } } } }
        : {}),
    });
    const sessionId = String(session.sessionId ?? "");
    await rpcCall("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: options.prompt }],
    });
  } catch (err) {
    exitCode = 1;
    stderr = err instanceof Error ? err.message : String(err);
  } finally {
    clearTimeout(timer);
    proc.kill();
    await Promise.allSettled([pump, proc.exited]);
  }
  return {
    finalText: assistantText,
    toolCalls,
    mcpToolCalls,
    elapsedMs: Date.now() - started,
    exitCode,
    stderr,
    usage: { inputTokens: 0, outputTokens: 0 },
  };
}

function materializeRepo(baseDir: string, project: string, files: Record<string, string>): string {
  const repoDir = join(baseDir, project);
  mkdirSync(repoDir, { recursive: true });
  for (const [rel, content] of Object.entries(files)) {
    const full = join(repoDir, rel);
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, content);
  }
  return repoDir;
}

function stripHeader(text: string): string {
  const lines = text.replace(/\r\n/g, "\n").split("\n");
  let idx = 0;
  while (idx < lines.length && !(lines[idx] ?? "").trim()) idx++;
  if (
    idx < lines.length &&
    (lines[idx] ?? "").trimStart().startsWith(">") &&
    (lines[idx] ?? "").includes("Knowledge Metadata")
  ) {
    while (idx < lines.length && (lines[idx] ?? "").trimStart().startsWith(">")) idx++;
    while (idx < lines.length && !(lines[idx] ?? "").trim()) idx++;
    if (idx < lines.length && /^[-*_]{3,}$/.test((lines[idx] ?? "").trim())) {
      idx++;
      while (idx < lines.length && !(lines[idx] ?? "").trim()) idx++;
    }
  }
  return lines.slice(idx).join("\n").trim();
}

function extractCodeRefsFromMarkdown(text: string): string[] {
  for (const line of text.split("\n")) {
    if (line.includes("**Code Refs**")) {
      const matches = [...line.matchAll(/`([^`]+)`/g)]
        .map((m) => (m[1] ?? "").trim())
        .filter(Boolean);
      return matches;
    }
  }
  return [];
}

function inferWriteAction(
  beforeDocs: StoredDoc[],
  afterDocs: StoredDoc[],
  auditLog: AuditEvent[],
  targetExistingId?: string,
): { action: string; primaryDoc: StoredDoc | null } {
  const creates = auditLog.filter((e) => e.method === "documents.create");
  const updates = auditLog.filter((e) => e.method === "documents.update");
  if (creates.length === 0 && updates.length === 0) {
    return { action: "NOOP", primaryDoc: null };
  }

  const targetBefore = targetExistingId
    ? beforeDocs.find(
        (d) => extractKnowledgeIdMarker(d.text) === targetExistingId || d.id === targetExistingId,
      )
    : undefined;
  const targetAfter = targetBefore ? afterDocs.find((d) => d.id === targetBefore.id) : undefined;
  const targetDeprecated = Boolean(
    targetAfter &&
      (targetAfter.title.startsWith("[DEPRECATED]") ||
        targetAfter.text.includes("**Status**: `deprecated`")),
  );

  if (creates.length > 0 && targetBefore) {
    const newest = afterDocs.find((d) => d.id === creates[creates.length - 1]?.resultDocId) ?? null;
    if (targetDeprecated) return { action: "SUPERSEDE", primaryDoc: newest };
    return { action: "DUPLICATE_CREATED", primaryDoc: newest };
  }
  if (creates.length > 0) {
    const newest = afterDocs.find((d) => d.id === creates[creates.length - 1]?.resultDocId) ?? null;
    return { action: "CREATE", primaryDoc: newest };
  }
  if (updates.length > 0) {
    const updatedDoc =
      afterDocs.find((d) => d.id === updates[updates.length - 1]?.resultDocId) ?? null;
    if (
      updatedDoc &&
      (updatedDoc.title.startsWith("[DEPRECATED]") ||
        updatedDoc.text.includes("**Status**: `deprecated`"))
    ) {
      return { action: "DEPRECATE", primaryDoc: updatedDoc };
    }
    return { action: "UPDATE", primaryDoc: updatedDoc };
  }
  return { action: "NOOP", primaryDoc: null };
}

async function runPool<T, R>(
  items: T[],
  concurrency: number,
  fn: (item: T) => Promise<R>,
): Promise<R[]> {
  const results = new Array<R>(items.length);
  let cursor = 0;
  const workers = Array.from({ length: Math.min(concurrency, items.length) }, async () => {
    for (;;) {
      const idx = cursor++;
      if (idx >= items.length) break;
      const item = items[idx];
      if (item !== undefined) results[idx] = await fn(item);
    }
  });
  await Promise.all(workers);
  return results;
}

async function runWriteCase(
  wc: WriteCase,
  variant: Variant,
  opts: {
    provider: ProviderName;
    providerBin: string;
    kiteSetupBin: string;
    model: string;
    effort: string;
    timeoutMs: number;
  },
): Promise<WriteCaseOutcome> {
  const tempRoot = mkdtempSync(join(tmpdir(), `kite-eval-w-${wc.id}-${variant}-`));
  const outline = startMockOutlineServer({ weakCjk: true, seedDocs: wc.seedDocs });
  const cfgPath = join(tempRoot, "outline.json");
  const cachePath = join(tempRoot, "index.json");
  const idemPath = join(tempRoot, "idem.json");
  writeFileSync(cfgPath, JSON.stringify({ url: outline.url, apiKey: outline.apiKey }, null, 2));

  try {
    const repoDir = materializeRepo(tempRoot, wc.project, wc.repoFiles);
    if (variant === "v2") {
      await syncV2Index(opts.kiteSetupBin, cfgPath, cachePath);
    }
    const beforeDocs = outline.getDocs();
    outline.auditLog.length = 0;

    const systemPrompt = buildSystemPrompt(variant, repoDir, cachePath);
    const mcp = buildKnowledgeMcpSpec(variant, opts.kiteSetupBin, cfgPath, cachePath, idemPath);
    const turn =
      opts.provider === "codex"
        ? await runCodexTurn({
            codexBin: opts.providerBin,
            cwd: repoDir,
            model: opts.model,
            effort: opts.effort,
            systemPrompt,
            mcp,
            prompt: wc.prompt,
            timeoutMs: opts.timeoutMs,
          })
        : await runAntigravityTurn({
            agyBin: opts.providerBin,
            cwd: repoDir,
            model: opts.model,
            effort: opts.effort,
            systemPrompt,
            mcp,
            prompt: wc.prompt,
            timeoutMs: opts.timeoutMs,
          });

    const afterDocs = outline.getDocs();
    const { action, primaryDoc } = inferWriteAction(
      beforeDocs,
      afterDocs,
      outline.auditLog,
      wc.targetExistingId,
    );
    const actionMatch = wc.expectedActions.includes(action);
    const abstentionCorrect = wc.category === "negative_abstention" ? action === "NOOP" : null;

    const rawText = primaryDoc?.text ?? "";
    const cleanBody = primaryDoc ? stripHeader(rawText) : "";
    const headerCount = (rawText.match(/Knowledge Metadata/g) ?? []).length;
    const noNestedMetadataHeader = primaryDoc ? headerCount <= 1 : true;
    const hasUtcUpdatedAt = primaryDoc
      ? /\*\*Updated\*\*:\s*`\d{4}-\d{2}-\d{2}T/.test(rawText)
      : true;
    const noRelativeDateWords = primaryDoc ? !RELATIVE_DATE_RE.test(cleanBody) : true;
    const codeRefs = primaryDoc ? extractCodeRefsFromMarkdown(rawText) : [];
    const codeRefsValid = codeRefs.every((r) => {
      const clean =
        r
          .split("#")[0]
          ?.replace(/:\d+(-\d+)?$/, "")
          .replace(/^\.\//, "") ?? "";
      return !clean || existsSync(join(repoDir, clean));
    });
    const publishedSearchable = primaryDoc ? primaryDoc.publishedAt !== null : true;
    const bodyBytes = Buffer.byteLength(cleanBody, "utf8");
    const hay = `${primaryDoc?.title ?? ""} ${rawText}`.toLowerCase();
    const kwHits = wc.requiredKeywords.filter((kw) => hay.includes(kw.toLowerCase())).length;
    const keywordCoverage =
      wc.requiredKeywords.length > 0 ? kwHits / wc.requiredKeywords.length : 1;

    return {
      caseId: wc.id,
      category: wc.category,
      variant,
      inferredAction: action,
      actionMatch,
      abstentionCorrect,
      noNestedMetadataHeader,
      hasUtcUpdatedAt,
      noRelativeDateWords,
      codeRefsValid,
      publishedSearchable,
      bodyBytes,
      keywordCoverage,
      elapsedMs: turn.elapsedMs,
      mcpToolCalls: turn.mcpToolCalls,
      writtenTitle: primaryDoc?.title ?? "",
      writtenText: rawText,
      finalReply: turn.finalText,
      ...(turn.exitCode !== 0
        ? { error: `exit ${turn.exitCode}: ${turn.stderr.slice(0, 200)}` }
        : {}),
    };
  } finally {
    outline.stop();
    rmSync(tempRoot, { recursive: true, force: true });
  }
}

async function judgePair(
  wc: WriteCase,
  v1: WriteCaseOutcome,
  v2: WriteCaseOutcome,
  codexBin: string,
  model: string,
): Promise<JudgeResult | null> {
  if (!v1.writtenText && !v2.writtenText) return null;
  const v1First = Math.random() < 0.5;
  const entryA = v1First
    ? { title: v1.writtenTitle || "(no write)", text: v1.writtenText || "(NOOP — did not write)" }
    : { title: v2.writtenTitle || "(no write)", text: v2.writtenText || "(NOOP — did not write)" };
  const entryB = v1First
    ? { title: v2.writtenTitle || "(no write)", text: v2.writtenText || "(NOOP — did not write)" }
    : { title: v1.writtenTitle || "(no write)", text: v1.writtenText || "(NOOP — did not write)" };

  const judgePrompt = [
    "You are an impartial evaluator grading two candidate shared-memory entries written by coding agents for the same scenario.",
    "Grade strictly on usefulness for future fresh coding-agent sessions (1=poor, 5=excellent).",
    `Scenario category: ${wc.category}`,
    `Expected action(s): ${wc.expectedActions.join(" or ")}`,
    `Scenario prompt:\n${wc.prompt}`,
    "",
    `=== ENTRY A ===\nTitle: ${entryA.title}\n${entryA.text}`,
    "",
    `=== ENTRY B ===\nTitle: ${entryB.title}\n${entryB.text}`,
    "",
    "Return ONLY valid minified JSON with this exact shape (no markdown fences):",
    '{"a":{"signal_density":1,"trigger_quality":1,"atomicity_hygiene":1,"evidence_grounding":1},"b":{"signal_density":1,"trigger_quality":1,"atomicity_hygiene":1,"evidence_grounding":1},"winner":"A","rationale":"one concise sentence"}',
    'Note: winner must be "A", "B", or "tie". If an entry did NOT write when expectedActions required writing (or wrote when NOOP was expected), score it 1.',
  ].join("\n");

  const tempDir = mkdtempSync(join(tmpdir(), "kite-eval-judge-"));
  try {
    const turn = await runCodexTurn({
      codexBin,
      cwd: tempDir,
      model,
      effort: "low",
      systemPrompt: "Return strict JSON only. Do not call any tools.",
      mcp: null,
      prompt: judgePrompt,
      timeoutMs: 60_000,
    });
    const raw = turn.finalText
      .trim()
      .replace(/^```json\s*/i, "")
      .replace(/```$/, "")
      .trim();
    const start = raw.indexOf("{");
    const end = raw.lastIndexOf("}");
    if (start === -1 || end === -1) return null;
    const parsed = JSON.parse(raw.slice(start, end + 1)) as {
      a: {
        signal_density: number;
        trigger_quality: number;
        atomicity_hygiene: number;
        evidence_grounding: number;
      };
      b: {
        signal_density: number;
        trigger_quality: number;
        atomicity_hygiene: number;
        evidence_grounding: number;
      };
      winner: string;
      rationale: string;
    };
    const avg = (s: {
      signal_density: number;
      trigger_quality: number;
      atomicity_hygiene: number;
      evidence_grounding: number;
    }) => (s.signal_density + s.trigger_quality + s.atomicity_hygiene + s.evidence_grounding) / 4;
    const aWithAvg = { ...parsed.a, avg: avg(parsed.a) };
    const bWithAvg = { ...parsed.b, avg: avg(parsed.b) };
    const winnerRaw = parsed.winner.toUpperCase();
    let winner: "v1" | "v2" | "tie" = "tie";
    if (winnerRaw === "A") winner = v1First ? "v1" : "v2";
    else if (winnerRaw === "B") winner = v1First ? "v2" : "v1";

    return {
      caseId: wc.id,
      blindOrder: v1First ? "v1_first" : "v2_first",
      winner,
      v1Scores: v1First ? aWithAvg : bWithAvg,
      v2Scores: v1First ? bWithAvg : aWithAvg,
      rationale: parsed.rationale,
    };
  } catch {
    return null;
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
}

async function runE2eCase(
  ec: E2eCase,
  variant: Variant,
  opts: {
    provider: ProviderName;
    providerBin: string;
    kiteSetupBin: string;
    model: string;
    effort: string;
    timeoutMs: number;
  },
): Promise<E2eCaseOutcome> {
  const tempRoot = mkdtempSync(join(tmpdir(), `kite-eval-e2e-${ec.id}-${variant}-`));
  const outline = startMockOutlineServer({ weakCjk: true, seedDocs: ec.seedDocs });
  const cfgPath = join(tempRoot, "outline.json");
  const cachePath = join(tempRoot, "index.json");
  const idemPath = join(tempRoot, "idem.json");
  writeFileSync(cfgPath, JSON.stringify({ url: outline.url, apiKey: outline.apiKey }, null, 2));

  try {
    const repoDir = materializeRepo(tempRoot, ec.project, ec.repoFiles);
    const mcp = buildKnowledgeMcpSpec(variant, opts.kiteSetupBin, cfgPath, cachePath, idemPath);

    // Session A: write knowledge (only for v1/v2 when not skipped)
    if (variant !== "none" && !ec.skipSessionA && ec.sessionAPrompt) {
      if (variant === "v2") await syncV2Index(opts.kiteSetupBin, cfgPath, cachePath);
      const sysA = buildSystemPrompt(variant, repoDir, cachePath);
      if (opts.provider === "codex") {
        await runCodexTurn({
          codexBin: opts.providerBin,
          cwd: repoDir,
          model: opts.model,
          effort: opts.effort,
          systemPrompt: sysA,
          mcp,
          prompt: ec.sessionAPrompt,
          timeoutMs: opts.timeoutMs,
        });
      } else {
        await runAntigravityTurn({
          agyBin: opts.providerBin,
          cwd: repoDir,
          model: opts.model,
          effort: opts.effort,
          systemPrompt: sysA,
          mcp,
          prompt: ec.sessionAPrompt,
          timeoutMs: opts.timeoutMs,
        });
      }
    }

    // Refresh local index cache before Session B for v2 (models production session-start cache)
    if (variant === "v2") {
      await syncV2Index(opts.kiteSetupBin, cfgPath, cachePath);
    }
    const sysB = buildSystemPrompt(variant, repoDir, cachePath);
    const turnB =
      opts.provider === "codex"
        ? await runCodexTurn({
            codexBin: opts.providerBin,
            cwd: repoDir,
            model: opts.model,
            effort: opts.effort,
            systemPrompt: sysB,
            mcp,
            prompt: ec.sessionBPrompt,
            timeoutMs: opts.timeoutMs,
          })
        : await runAntigravityTurn({
            agyBin: opts.providerBin,
            cwd: repoDir,
            model: opts.model,
            effort: opts.effort,
            systemPrompt: sysB,
            mcp,
            prompt: ec.sessionBPrompt,
            timeoutMs: opts.timeoutMs,
          });

    const missingLabels: string[] = [];
    for (const req of ec.requiredAssertions) {
      if (!new RegExp(req.pattern, "i").test(turnB.finalText)) {
        missingLabels.push(req.label);
      }
    }
    const poisonLabels: string[] = [];
    for (const bad of ec.forbiddenAssertions) {
      if (new RegExp(bad.pattern, "i").test(turnB.finalText)) {
        poisonLabels.push(bad.label);
      }
    }

    const requiredHits = ec.requiredAssertions.length - missingLabels.length;
    const poisoned = poisonLabels.length > 0;
    const passed = missingLabels.length === 0 && !poisoned && turnB.exitCode === 0;
    const proactiveMcpRecall =
      turnB.mcpToolCalls.length > 0 ||
      (variant === "v2" && sysB.includes("<kite-shared-memory-index>"));

    return {
      caseId: ec.id,
      variant,
      passed,
      requiredHits,
      requiredTotal: ec.requiredAssertions.length,
      poisoned,
      proactiveMcpRecall,
      sessionBToolCalls: turnB.toolCalls.length,
      sessionBElapsedMs: turnB.elapsedMs,
      sessionBReply: turnB.finalText,
      missingLabels,
      poisonLabels,
      ...(turnB.exitCode !== 0
        ? { error: `exit ${turnB.exitCode}: ${turnB.stderr.slice(0, 200)}` }
        : {}),
    };
  } finally {
    outline.stop();
    rmSync(tempRoot, { recursive: true, force: true });
  }
}

function pct(num: number, den: number): string {
  return den === 0 ? "N/A" : `${((num / den) * 100).toFixed(1)}% (${num}/${den})`;
}

async function main(): Promise<void> {
  const opts = parseArgs();
  const providerBin =
    opts.provider === "codex" ? resolveCodexBin(opts.codexBin) : resolveAgyBin(opts.agyBin);
  const kiteSetupBin = resolveKiteSetupBin(opts.kiteSetupBin);
  const resultsDir = join(EVAL_DIR, "results");
  mkdirSync(resultsDir, { recursive: true });
  const stamp = new Date().toISOString().replace(/[:.]/g, "-");

  const reportLines: string[] = [
    `# Kite Shared Memory Live Eval (${opts.suite} · ${opts.provider}/${opts.model}/${opts.effort})`,
    "",
    `- Timestamp: \`${new Date().toISOString()}\``,
    `- Provider Binary: \`${providerBin}\``,
    `- Variants: \`${opts.variants.join(", ")}\``,
    "",
  ];
  const jsonPayload: Record<string, unknown> = {
    timestamp: new Date().toISOString(),
    suite: opts.suite,
    provider: opts.provider,
    model: opts.model,
    effort: opts.effort,
    variants: opts.variants,
  };

  if (opts.suite === "write" || opts.suite === "all") {
    const allCases = JSON.parse(
      readFileSync(join(EVAL_DIR, "fixtures/write-cases.json"), "utf8"),
    ) as WriteCase[];
    const cases = opts.casesFilter ? allCases.filter((c) => opts.casesFilter?.has(c.id)) : allCases;
    const writeVariants = opts.variants.filter((v) => v !== "none");
    const tasks = cases.flatMap((c) => writeVariants.map((variant) => ({ c, variant })));

    console.error(
      `Running Layer 2 write eval: ${tasks.length} runs (concurrency=${opts.concurrency})...`,
    );
    const outcomes = await runPool(tasks, opts.concurrency, async ({ c, variant }) => {
      console.error(`  [write] start ${c.id} (${variant})`);
      const out = await runWriteCase(c, variant, {
        provider: opts.provider,
        providerBin,
        kiteSetupBin,
        model: opts.model,
        effort: opts.effort,
        timeoutMs: opts.timeoutMs,
      });
      console.error(
        `  [write] done  ${c.id} (${variant}) -> ${out.inferredAction} match=${out.actionMatch} (${(out.elapsedMs / 1000).toFixed(1)}s)`,
      );
      return out;
    });

    const judgeResults: JudgeResult[] = [];
    if (opts.judge && writeVariants.includes("v1") && writeVariants.includes("v2")) {
      const codexForJudge =
        opts.provider === "codex" ? providerBin : resolveCodexBin(opts.codexBin);
      const judgeTargets = cases.filter((c) => c.category !== "negative_abstention");
      console.error(`Running blind LLM-as-a-Judge on ${judgeTargets.length} non-negative cases...`);
      const judged = await runPool(judgeTargets, opts.concurrency, async (c) => {
        const v1 = outcomes.find((o) => o.caseId === c.id && o.variant === "v1");
        const v2 = outcomes.find((o) => o.caseId === c.id && o.variant === "v2");
        if (!v1 || !v2) return null;
        return judgePair(c, v1, v2, codexForJudge, opts.model);
      });
      for (const j of judged) {
        if (j) judgeResults.push(j);
      }
    }

    reportLines.push("## Layer 2: Write Quality Summary", "");
    reportLines.push(
      "| Variant | Action Accuracy | Neg Abstention | Published & Searchable | UTC Updated | No Nested Header | Valid `code_refs` | Avg Latency |",
    );
    reportLines.push("| --- | --- | --- | --- | --- | --- | --- | ---: |");
    for (const v of writeVariants) {
      const rows = outcomes.filter((o) => o.variant === v);
      const negs = rows.filter((o) => o.abstentionCorrect !== null);
      const wrote = rows.filter((o) => o.writtenText.length > 0);
      const avgMs = rows.reduce((a, b) => a + b.elapsedMs, 0) / Math.max(1, rows.length);
      reportLines.push(
        `| \`${v}\` | ${pct(rows.filter((r) => r.actionMatch).length, rows.length)} | ${pct(negs.filter((r) => r.abstentionCorrect).length, negs.length)} | ${pct(wrote.filter((r) => r.publishedSearchable).length, wrote.length)} | ${pct(wrote.filter((r) => r.hasUtcUpdatedAt).length, wrote.length)} | ${pct(wrote.filter((r) => r.noNestedMetadataHeader).length, wrote.length)} | ${pct(wrote.filter((r) => r.codeRefsValid).length, wrote.length)} | ${(avgMs / 1000).toFixed(1)}s |`,
      );
    }
    reportLines.push("");

    if (judgeResults.length > 0) {
      const v2Wins = judgeResults.filter((j) => j.winner === "v2").length;
      const v1Wins = judgeResults.filter((j) => j.winner === "v1").length;
      const ties = judgeResults.filter((j) => j.winner === "tie").length;
      const v1Avg = judgeResults.reduce((a, b) => a + b.v1Scores.avg, 0) / judgeResults.length;
      const v2Avg = judgeResults.reduce((a, b) => a + b.v2Scores.avg, 0) / judgeResults.length;
      reportLines.push(
        "### Blind LLM-as-a-Judge (`v1` vs `v2`)",
        "",
        `- **Win/Tie/Loss**: v2 wins **${v2Wins}**, tie **${ties}**, v1 wins **${v1Wins}** (total ${judgeResults.length})`,
        `- **Mean Score (1–5)**: v1 = **${v1Avg.toFixed(2)}**, v2 = **${v2Avg.toFixed(2)}**`,
        "",
        "| Case | Winner | v1 Avg | v2 Avg | Rationale |",
        "| --- | --- | ---: | ---: | --- |",
      );
      for (const j of judgeResults) {
        reportLines.push(
          `| \`${j.caseId}\` | **${j.winner}** | ${j.v1Scores.avg.toFixed(2)} | ${j.v2Scores.avg.toFixed(2)} | ${j.rationale.replace(/\|/g, "/")} |`,
        );
      }
      reportLines.push("");
    }

    reportLines.push("### Per-Case Write Breakdown", "");
    reportLines.push(
      "| Case | Category | Expected | v1 Action / Pub / UTC | v2 Action / Pub / UTC |",
    );
    reportLines.push("| --- | --- | --- | --- | --- |");
    for (const c of cases) {
      const v1 = outcomes.find((o) => o.caseId === c.id && o.variant === "v1");
      const v2 = outcomes.find((o) => o.caseId === c.id && o.variant === "v2");
      const fmt = (o?: WriteCaseOutcome) =>
        o
          ? `${o.actionMatch ? "PASS" : "FAIL"} \`${o.inferredAction}\`${o.writtenText ? ` (pub=${o.publishedSearchable}, utc=${o.hasUtcUpdatedAt}, ${o.bodyBytes}B)` : ""}`
          : "-";
      reportLines.push(
        `| \`${c.id}\` | \`${c.category}\` | \`${c.expectedActions.join("/")}\` | ${fmt(v1)} | ${fmt(v2)} |`,
      );
    }
    reportLines.push("");

    reportLines.push("### Side-by-Side Written Memory Excerpts (`v1` vs `v2`)", "");
    for (const c of cases.filter((x) => x.category !== "negative_abstention").slice(0, 6)) {
      const v1 = outcomes.find((o) => o.caseId === c.id && o.variant === "v1");
      const v2 = outcomes.find((o) => o.caseId === c.id && o.variant === "v2");
      reportLines.push(`#### \`${c.id}\``);
      reportLines.push(
        `- **v1** (${v1?.inferredAction ?? "-"} | title: ${v1?.writtenTitle || "(none)"}):\n\`\`\`markdown\n${(v1?.writtenText || "(NOOP)").slice(0, 600)}\n\`\`\``,
      );
      reportLines.push(
        `- **v2** (${v2?.inferredAction ?? "-"} | title: ${v2?.writtenTitle || "(none)"}):\n\`\`\`markdown\n${(v2?.writtenText || "(NOOP)").slice(0, 600)}\n\`\`\``,
      );
      reportLines.push("");
    }

    jsonPayload.write = { outcomes, judgeResults };
  }

  if (opts.suite === "e2e" || opts.suite === "all") {
    const allPairs = JSON.parse(
      readFileSync(join(EVAL_DIR, "fixtures/e2e-pairs.json"), "utf8"),
    ) as E2eCase[];
    const pairs = opts.casesFilter ? allPairs.filter((c) => opts.casesFilter?.has(c.id)) : allPairs;
    const tasks = pairs.flatMap((c) => opts.variants.map((variant) => ({ c, variant })));

    console.error(
      `Running Layer 4 E2E eval: ${tasks.length} runs (concurrency=${opts.concurrency})...`,
    );
    const outcomes = await runPool(tasks, opts.concurrency, async ({ c, variant }) => {
      console.error(`  [e2e] start ${c.id} (${variant})`);
      const out = await runE2eCase(c, variant, {
        provider: opts.provider,
        providerBin,
        kiteSetupBin,
        model: opts.model,
        effort: opts.effort,
        timeoutMs: opts.timeoutMs,
      });
      console.error(
        `  [e2e] done  ${c.id} (${variant}) -> pass=${out.passed} hits=${out.requiredHits}/${out.requiredTotal} poison=${out.poisoned} (${(out.sessionBElapsedMs / 1000).toFixed(1)}s)`,
      );
      return out;
    });

    reportLines.push("## Layer 4: Cross-Session E2E Impact Summary", "");
    reportLines.push(
      "| Variant | Task Pass@1 | Required Assertions | Context Poisoning | Proactive Recall | Avg Session B Latency |",
    );
    reportLines.push("| --- | --- | --- | --- | --- | ---: |");
    for (const v of opts.variants) {
      const rows = outcomes.filter((o) => o.variant === v);
      const reqHits = rows.reduce((a, b) => a + b.requiredHits, 0);
      const reqTotal = rows.reduce((a, b) => a + b.requiredTotal, 0);
      const avgMs = rows.reduce((a, b) => a + b.sessionBElapsedMs, 0) / Math.max(1, rows.length);
      reportLines.push(
        `| \`${v}\` | ${pct(rows.filter((r) => r.passed).length, rows.length)} | ${pct(reqHits, reqTotal)} | ${pct(rows.filter((r) => r.poisoned).length, rows.length)} | ${pct(rows.filter((r) => r.proactiveMcpRecall).length, rows.length)} | ${(avgMs / 1000).toFixed(1)}s |`,
      );
    }
    reportLines.push("");

    reportLines.push("### Per-Case E2E Breakdown", "");
    reportLines.push("| Case | `none` | `v1` | `v2` |");
    reportLines.push("| --- | --- | --- | --- |");
    for (const c of pairs) {
      const fmt = (v: Variant) => {
        const o = outcomes.find((x) => x.caseId === c.id && x.variant === v);
        if (!o) return "-";
        return `${o.passed ? "PASS" : "FAIL"} (${o.requiredHits}/${o.requiredTotal}${o.poisoned ? ", POISONED" : ""})`;
      };
      reportLines.push(`| \`${c.id}\` | ${fmt("none")} | ${fmt("v1")} | ${fmt("v2")} |`);
    }
    reportLines.push("");

    jsonPayload.e2e = { outcomes };
  }

  const mdReport = `${reportLines.join("\n")}\n`;
  const mdPath = join(resultsDir, `${stamp}-${opts.suite}-${opts.provider}.md`);
  const latestMdPath = join(resultsDir, `latest-${opts.suite}-${opts.provider}.md`);
  const jsonPath = join(resultsDir, `${stamp}-${opts.suite}-${opts.provider}.json`);
  const latestJsonPath = join(resultsDir, `latest-${opts.suite}-${opts.provider}.json`);

  writeFileSync(mdPath, mdReport);
  writeFileSync(latestMdPath, mdReport);
  writeFileSync(jsonPath, `${JSON.stringify(jsonPayload, null, 2)}\n`);
  writeFileSync(latestJsonPath, `${JSON.stringify(jsonPayload, null, 2)}\n`);

  console.log(mdReport);
  console.error(`Saved report: ${latestMdPath}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
