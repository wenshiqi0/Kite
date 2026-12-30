import {
  closeSync,
  constants,
  existsSync,
  fstatSync,
  openSync,
  readSync,
  realpathSync,
  statSync,
} from "node:fs";
import { isAbsolute, join } from "node:path";
import {
  check,
  isManagedProvider,
  type Json,
  type ObjectValue,
  optionalString,
  type Provider,
  SESSION_ID,
  type SessionRecord,
  UUID,
} from "@kite/protocol";
import { home, run } from "@kite/runtime";
import { optionalObject } from "@kite/runtime/socket";
import { catalogRead } from "./catalog";
import { codexHistoryFiles } from "./codex-storage";
import { harnessDirectory } from "./harness";
import { renderTodoContext, stripInjectedKiteContext } from "./kite-context";
import { historyRows } from "./managed-history";
import { nativeHistoryFile } from "./native-history";
import { type GitWorkspaceSummary, sessionGitWorkspace } from "./worktrees";

export const MAX_HANDOFF_BRIEF_BYTES = 64 * 1024;
export const MAX_GIT_STATUS_BYTES = 2 * 1024;
export const MAX_GIT_DIFF_STAT_BYTES = 2 * 1024;
export const MAX_RECENT_SUMMARY_BYTES = 8 * 1024;
const MAX_SUGGESTED_PROMPT_BYTES = 16 * 1024;
const TAIL_SCAN_BYTES = 512 * 1024;
const MAX_HANDOFF_SCAN_BYTES = 32 * 1024 * 1024;
const HANDOFF_HEAD_BYTES = 128 * 1024;
const HANDOFF_CHUNK_BYTES = 256 * 1024;
const MAX_PREFIX_LINE_BYTES = 512 * 1024;
const MAX_RECENT_TURNS = 8;
const MAX_TURN_BYTES = 1536;
const MAX_INITIAL_USER_BYTES = 768;
const TRUNCATED_SUFFIX = "\n… (truncated)";

const SENSITIVE_PATH_PATTERN =
  /(?:^|\/)\.env(?:\.|$)|\.(?:pem|key|p12|pfx|jks)$|(?:^|\/)(?:id_rsa|id_ed25519|id_ecdsa|credentials\.json|service[-_]?account\.json)$/i;

export interface SessionHandoffBrief {
  session_id: string;
  title: string;
  provider: Provider;
  cwd?: string;
  git_workspace?: GitWorkspaceSummary;
  git_status_summary?: string;
  git_diff_stat?: string;
  recent_summary: string;
  suggested_prompt: string;
  captured_ms: number;
}

function stripUnsafeControl(text: string): string {
  let out = "";
  for (let i = 0; i < text.length; i++) {
    const code = text.charCodeAt(i);
    if (code === 10 || code === 9 || (code >= 32 && code !== 127)) {
      out += text[i];
    } else if (code === 13) {
      // Normalize CRLF -> LF by dropping CR.
    }
  }
  return out;
}

function truncateUtf8(text: string, maxBytes: number, suffix = TRUNCATED_SUFFIX): string {
  if (maxBytes <= 0) return "";
  const encoded = Buffer.from(text, "utf8");
  if (encoded.length <= maxBytes) return text;
  const suffixBuf = Buffer.from(suffix, "utf8");
  if (suffixBuf.length >= maxBytes) {
    let end = maxBytes;
    while (end > 0 && ((encoded[end] ?? 0) & 0xc0) === 0x80) end--;
    return encoded.subarray(0, end).toString("utf8");
  }
  let end = maxBytes - suffixBuf.length;
  while (end > 0 && ((encoded[end] ?? 0) & 0xc0) === 0x80) end--;
  return `${encoded.subarray(0, end).toString("utf8").trimEnd()}${suffix}`;
}

export function scrubHandoffText(raw: string): string {
  let text = stripUnsafeControl(raw);
  text = text.replace(
    /-----BEGIN [A-Z0-9 ]+ PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]+ PRIVATE KEY-----/g,
    "[REDACTED_PRIVATE_KEY]",
  );
  text = text.replace(/\bBearer\s+[A-Za-z0-9._~+/=-]{20,}/g, "Bearer [REDACTED]");
  text = text.replace(
    /\b(?:sk-(?:proj-|ant-)?|ghp_|gho_|ghu_|github_pat_|AIza|xox[baprs]-|AKIA)[A-Za-z0-9_-]{16,}\b/g,
    "[REDACTED]",
  );
  text = text.replace(
    /\b([A-Z0-9_]*(?:API_KEY|SECRET_KEY|ACCESS_TOKEN|PRIVATE_KEY|PASSWORD|CLIENT_SECRET))\s*=\s*["']?[^\s"']{12,}["']?/g,
    "$1=[REDACTED]",
  );
  text = text.replace(/\n{3,}/g, "\n\n").trim();
  return text;
}

function isSensitiveStatusLine(line: string): boolean {
  const pathPart = line.slice(3).trim();
  if (!pathPart) return false;
  const parts = pathPart.includes(" -> ") ? pathPart.split(" -> ") : [pathPart];
  return parts.some((part) => {
    const clean = part.trim().replace(/^["']|["']$/g, "");
    return SENSITIVE_PATH_PATTERN.test(clean);
  });
}

function isSensitiveDiffStatLine(line: string): boolean {
  const pipe = line.indexOf("|");
  if (pipe < 0) return false;
  const pathPart = line.slice(0, pipe).trim();
  const parts = pathPart.includes(" => ") ? pathPart.split(" => ") : [pathPart];
  return parts.some((part) => {
    const clean = part.trim().replace(/[{}]/g, "");
    return SENSITIVE_PATH_PATTERN.test(clean);
  });
}

async function readGitStatusSummary(cwd: string): Promise<string | undefined> {
  const result = await run(["git", "-C", cwd, "status", "--short", "--untracked-files=normal"], {
    timeout: 3000,
    allowFailure: true,
  });
  if (result.code !== 0) return undefined;
  const lines = stripUnsafeControl(result.stdout.toString("utf8"))
    .split("\n")
    .filter((line) => line.trim().length > 0 && !isSensitiveStatusLine(line));
  if (!lines.length) return undefined;
  return truncateUtf8(lines.join("\n"), MAX_GIT_STATUS_BYTES);
}

async function readGitDiffStat(cwd: string): Promise<string | undefined> {
  let result = await run(["git", "-C", cwd, "diff", "--stat", "HEAD"], {
    timeout: 3000,
    allowFailure: true,
  });
  if (result.code !== 0) {
    result = await run(["git", "-C", cwd, "diff", "--stat"], {
      timeout: 3000,
      allowFailure: true,
    });
  }
  if (result.code !== 0) return undefined;
  const lines = stripUnsafeControl(result.stdout.toString("utf8"))
    .split("\n")
    .map((line) => line.trimEnd())
    .filter((line) => line.trim().length > 0 && !isSensitiveDiffStatLine(line));
  if (!lines.length) return undefined;
  return truncateUtf8(lines.join("\n"), MAX_GIT_DIFF_STAT_BYTES);
}

async function resolveHistoryFile(record: SessionRecord): Promise<string | undefined> {
  const ref = record.reference;
  if (!ref) return undefined;
  try {
    if (
      isManagedProvider(record.provider) &&
      ref.source === "kite:harness" &&
      ref.kind === "id" &&
      ref.agent === record.provider
    ) {
      const file = join(harnessDirectory(ref.value), "history.jsonl");
      return existsSync(file) ? file : undefined;
    }
    if (record.provider === "codex" && ref.agent === "codex") {
      if (ref.kind === "id" && UUID.test(ref.value)) {
        const projected = await nativeHistoryFile(ref.value).catch(() => null);
        if (projected && existsSync(projected)) return projected;
        const active = codexHistoryFiles(ref.value, false);
        if (active.length === 1 && active[0]) return active[0];
        const archived = codexHistoryFiles(ref.value, true);
        if (archived.length === 1 && archived[0]) return archived[0];
        return undefined;
      }
      if (ref.kind === "path" && isAbsolute(ref.value) && ref.value.endsWith(".jsonl")) {
        const codexHome = process.env.CODEX_HOME || join(home(), ".codex");
        if (!existsSync(codexHome) || !existsSync(ref.value)) return undefined;
        const real = realpathSync(ref.value);
        if (real.startsWith(`${realpathSync(codexHome)}/`)) return real;
      }
      return undefined;
    }
    if (record.provider === "claude" && ref.agent === "claude") {
      const claudeRoot = process.env.CLAUDE_CONFIG_DIR || join(home(), ".claude");
      if (!existsSync(claudeRoot)) return undefined;
      let candidate: string | undefined;
      if (ref.kind === "path" && isAbsolute(ref.value)) {
        candidate = ref.value;
      } else if (ref.kind === "id" && UUID.test(ref.value)) {
        const projectsDir = join(claudeRoot, "projects");
        if (existsSync(projectsDir)) {
          const matches = Array.from(
            new Bun.Glob(`**/${ref.value}.jsonl`).scanSync({
              cwd: projectsDir,
              absolute: true,
              onlyFiles: true,
            }),
          );
          if (matches.length === 1) candidate = matches[0];
        }
      }
      if (candidate && existsSync(candidate) && candidate.endsWith(".jsonl")) {
        const real = realpathSync(candidate);
        if (real.startsWith(`${realpathSync(claudeRoot)}/`)) return real;
      }
    }
  } catch {
    /* ignore unreadable or missing history sources */
  }
  return undefined;
}

function extractPublicText(content: Json | undefined): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const parts: string[] = [];
  for (const item of content) {
    if (typeof item === "string") {
      if (item.trim()) parts.push(item);
      continue;
    }
    const block = optionalObject(item);
    const type = optionalString(block.type);
    if (type === "text" || type === "input_text" || type === "output_text") {
      const text = optionalString(block.text);
      if (text.trim()) parts.push(text);
    }
  }
  return parts.join("\n");
}

interface PublicTurn {
  role: "user" | "assistant";
  text: string;
}

function parsePublicTurn(row: ObjectValue): PublicTurn | undefined {
  if (row.type === "response_item") {
    const payload = optionalObject(row.payload);
    if (payload.type !== "message") return undefined;
    if (payload.phase === "analysis" || payload.channel === "analysis") return undefined;
    const role = payload.role;
    if (role !== "user" && role !== "assistant") return undefined;
    const rawText = extractPublicText(payload.content);
    const cleaned = role === "user" ? stripInjectedKiteContext(rawText) : rawText;
    const text = scrubHandoffText(cleaned);
    return text ? { role, text } : undefined;
  }
  if (row.type === "user" || row.type === "assistant") {
    const message = optionalObject(row.message);
    const rawText = extractPublicText(message.content ?? row.content);
    const cleaned = row.type === "user" ? stripInjectedKiteContext(rawText) : rawText;
    const text = scrubHandoffText(cleaned);
    return text ? { role: row.type, text } : undefined;
  }
  return undefined;
}

function shouldSkipPrefixLine(line: string): boolean {
  if (!line || line.length > MAX_PREFIX_LINE_BYTES) return true;
  return (
    line.includes('"type":"kite_stream"') ||
    line.includes('"type":"function_call_output"') ||
    line.includes('"type":"custom_tool_call_output"') ||
    line.includes('"type":"function_call"') ||
    line.includes('"type":"custom_tool_call"') ||
    line.includes('"type":"reasoning"') ||
    line.includes('"type":"token_count"') ||
    line.includes('"type":"event_msg"')
  );
}

interface PrefixScanTail {
  leftover: Buffer;
  dropFollowingPartial: boolean;
}

function scanPrefixRange(
  fd: number,
  rangeStart: number,
  rangeEnd: number,
  dropFirstPartial: boolean,
  managed: boolean,
  onTurn: (turn: PublicTurn) => void,
): PrefixScanTail {
  if (rangeEnd <= rangeStart) {
    return { leftover: Buffer.alloc(0), dropFollowingPartial: dropFirstPartial };
  }
  const buf = Buffer.allocUnsafe(HANDOFF_CHUNK_BYTES);
  let offset = rangeStart;
  let leftover: Buffer = Buffer.alloc(0);
  let dropCurrentLine = dropFirstPartial;
  while (offset < rangeEnd) {
    const toRead = Math.min(HANDOFF_CHUNK_BYTES, rangeEnd - offset);
    const n = readSync(fd, buf, 0, toRead, offset);
    if (n <= 0) break;
    offset += n;
    const slice = buf.subarray(0, n);
    let pos = 0;
    while (pos < slice.length) {
      const nl = slice.indexOf(10, pos);
      if (nl === -1) {
        if (!dropCurrentLine) {
          const tailPart = slice.subarray(pos);
          if (leftover.length + tailPart.length > MAX_PREFIX_LINE_BYTES) {
            leftover = Buffer.alloc(0);
            dropCurrentLine = true;
          } else {
            leftover = leftover.length
              ? Buffer.concat([leftover, tailPart])
              : Buffer.from(tailPart);
          }
        }
        break;
      }
      if (dropCurrentLine) {
        dropCurrentLine = false;
        leftover = Buffer.alloc(0);
        pos = nl + 1;
        continue;
      }
      const segment = slice.subarray(pos, nl);
      const lineBuf = leftover.length ? Buffer.concat([leftover, segment]) : segment;
      leftover = Buffer.alloc(0);
      pos = nl + 1;
      if (lineBuf.length === 0 || lineBuf.length > MAX_PREFIX_LINE_BYTES) continue;
      const line = lineBuf.toString("utf8");
      if (shouldSkipPrefixLine(line)) continue;
      for (const row of historyRows([line], managed)) {
        const turn = parsePublicTurn(row);
        if (turn) onTurn(turn);
      }
    }
  }
  return { leftover, dropFollowingPartial: dropCurrentLine };
}

function readRecentSummaryFromHistory(file: string, managed: boolean): string {
  let fd: number | undefined;
  try {
    fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW);
    const info = fstatSync(fd);
    if (!info.isFile() || info.size === 0) return "";

    let initialUser: PublicTurn | undefined;
    const recentRing: Array<PublicTurn & { isInitial?: boolean }> = [];
    const pushTurn = (turn: PublicTurn) => {
      const previous = recentRing.at(-1);
      if (!managed && previous && previous.role === turn.role && previous.text === turn.text) {
        return;
      }
      let isInitial = false;
      if (!initialUser && turn.role === "user") {
        initialUser = {
          role: "user",
          text: truncateUtf8(turn.text, MAX_INITIAL_USER_BYTES, "…"),
        };
        isInitial = true;
      }
      recentRing.push({
        role: turn.role,
        text: truncateUtf8(turn.text, MAX_TURN_BYTES, "…"),
        ...(isInitial ? { isInitial: true } : {}),
      });
      if (recentRing.length > MAX_RECENT_TURNS) recentRing.shift();
    };

    const tailStart = Math.max(0, info.size - TAIL_SCAN_BYTES);
    let prefixTail: PrefixScanTail = { leftover: Buffer.alloc(0), dropFollowingPartial: false };
    if (tailStart > 0) {
      // Stream public messages before the 512 KiB tail by raw newline bytes so large tool
      // dumps or multi-byte UTF-8 chunk boundaries cannot drop or corrupt the initial user goal.
      const scanStart = Math.max(0, info.size - MAX_HANDOFF_SCAN_BYTES);
      if (scanStart > 0) {
        scanPrefixRange(fd, 0, Math.min(HANDOFF_HEAD_BYTES, tailStart), false, managed, (turn) => {
          if (!initialUser && turn.role === "user") {
            initialUser = {
              role: "user",
              text: truncateUtf8(turn.text, MAX_INITIAL_USER_BYTES, "…"),
            };
          }
        });
      }
      prefixTail = scanPrefixRange(fd, scanStart, tailStart, scanStart > 0, managed, pushTurn);
    }

    const tailSize = info.size - tailStart;
    const tailBuf = Buffer.alloc(tailSize);
    const n = readSync(fd, tailBuf, 0, tailSize, tailStart);
    const tailSlice = tailBuf.subarray(0, n);
    const stitched =
      !prefixTail.dropFollowingPartial && prefixTail.leftover.length > 0
        ? Buffer.concat([prefixTail.leftover, tailSlice])
        : tailSlice;
    const raw = stitched.toString("utf8");
    const lines = raw.split("\n");
    if (prefixTail.dropFollowingPartial) lines.shift();
    if (!raw.endsWith("\n")) lines.pop();

    for (const row of historyRows(lines, managed)) {
      const turn = parsePublicTurn(row);
      if (turn) pushTurn(turn);
    }
    if (!recentRing.length && !initialUser) return "";

    const kept = recentRing.map((entry) => ({
      isInitial: entry.isInitial === true,
      formatted: `${entry.role === "user" ? "User" : "Assistant"}: ${entry.text}`,
    }));
    const anchorLine = initialUser ? `Initial user request: ${initialUser.text}` : undefined;
    const renderKept = (): string => {
      const parts = kept.map((entry) => entry.formatted);
      if (anchorLine && !kept.some((entry) => entry.isInitial)) {
        return [anchorLine, ...parts].join("\n\n");
      }
      return parts.join("\n\n");
    };
    while (kept.length > 1 && Buffer.byteLength(renderKept(), "utf8") > MAX_RECENT_SUMMARY_BYTES) {
      kept.shift();
    }
    // If the anchor + final turn still exceeds the cap, reserve space for the initial anchor
    // before fitting the latest turn rather than truncating away the initial goal.
    if (
      anchorLine &&
      !kept.some((entry) => entry.isInitial) &&
      Buffer.byteLength(renderKept(), "utf8") > MAX_RECENT_SUMMARY_BYTES
    ) {
      const anchorBytes = Buffer.byteLength(`${anchorLine}\n\n`, "utf8");
      const last = kept.at(-1)?.formatted ?? "";
      const remaining = Math.max(0, MAX_RECENT_SUMMARY_BYTES - anchorBytes);
      return remaining > 0
        ? `${anchorLine}\n\n${truncateUtf8(last, remaining)}`
        : truncateUtf8(anchorLine, MAX_RECENT_SUMMARY_BYTES);
    }
    return truncateUtf8(renderKept(), MAX_RECENT_SUMMARY_BYTES);
  } catch {
    return "";
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

function buildSuggestedPrompt(params: {
  sessionId: string;
  title: string;
  provider: Provider;
  cwd?: string;
  gitWorkspace?: GitWorkspaceSummary;
  gitStatusSummary?: string;
  gitDiffStat?: string;
  recentSummary: string;
  todoContext?: string;
}): string {
  const sections: string[] = [];
  const label = params.title || params.sessionId.slice(0, 8);
  sections.push(
    `Continue task handed off from session "${label}" (provider: ${params.provider}, id: ${params.sessionId}).`,
  );
  if (params.cwd) {
    sections.push(`Working directory: ${params.cwd}`);
  }
  if (params.gitWorkspace) {
    const wt = params.gitWorkspace;
    sections.push(
      `Git workspace: ${wt.repo_name} (branch: ${wt.branch}${wt.linked ? ", linked worktree" : ""})`,
    );
  }
  if (params.gitStatusSummary) {
    sections.push(`Git status:\n${params.gitStatusSummary}`);
  }
  if (params.gitDiffStat) {
    sections.push(`Git diff stat:\n${params.gitDiffStat}`);
  }
  if (params.todoContext) {
    sections.push(`Active todo context (read-only reference):\n${params.todoContext}`);
  }
  if (params.recentSummary) {
    sections.push(`Recent conversation summary:\n${params.recentSummary}`);
  }
  sections.push(
    "Inspect the current workspace state and continue from where the previous session left off.",
  );
  return truncateUtf8(sections.join("\n\n"), MAX_SUGGESTED_PROMPT_BYTES);
}

function enforceBriefBudget(brief: SessionHandoffBrief): SessionHandoffBrief {
  const fit = () => Buffer.byteLength(JSON.stringify(brief), "utf8");
  if (fit() <= MAX_HANDOFF_BRIEF_BYTES) return brief;

  const over = fit() - MAX_HANDOFF_BRIEF_BYTES;
  const promptBudget = Math.max(256, Buffer.byteLength(brief.suggested_prompt, "utf8") - over - 64);
  brief.suggested_prompt = truncateUtf8(brief.suggested_prompt, promptBudget);
  if (fit() <= MAX_HANDOFF_BRIEF_BYTES) return brief;

  const overSummary = fit() - MAX_HANDOFF_BRIEF_BYTES;
  const summaryBudget = Math.max(
    0,
    Buffer.byteLength(brief.recent_summary, "utf8") - overSummary - 64,
  );
  brief.recent_summary = truncateUtf8(brief.recent_summary, summaryBudget);
  if (fit() <= MAX_HANDOFF_BRIEF_BYTES) return brief;

  if (brief.git_diff_stat) delete brief.git_diff_stat;
  if (fit() <= MAX_HANDOFF_BRIEF_BYTES) return brief;

  if (brief.git_status_summary) delete brief.git_status_summary;
  check(fit() <= MAX_HANDOFF_BRIEF_BYTES, "session handoff brief exceeds 64 KiB limit");
  return brief;
}

export async function sessionHandoffBrief(
  sessionId: string,
  _binary = "none",
): Promise<SessionHandoffBrief> {
  check(SESSION_ID.test(sessionId), "invalid session ID");
  const record = (await catalogRead()).sessions.find((row) => row.id === sessionId);
  check(record, "session not found");

  const title = [...stripUnsafeControl(record.title)].slice(0, 160).join("").trim();
  const cwd =
    typeof record.cwd === "string" && record.cwd.trim() && isAbsolute(record.cwd)
      ? record.cwd
      : undefined;

  let gitWorkspace: GitWorkspaceSummary | undefined;
  let gitStatusSummary: string | undefined;
  let gitDiffStat: string | undefined;
  if (cwd && existsSync(cwd)) {
    try {
      if (statSync(cwd).isDirectory()) {
        gitWorkspace = await sessionGitWorkspace(cwd, record.delegation?.writeLock === true);
        if (gitWorkspace) {
          [gitStatusSummary, gitDiffStat] = await Promise.all([
            readGitStatusSummary(cwd),
            readGitDiffStat(cwd),
          ]);
        }
      }
    } catch {
      /* ignore inaccessible workspace directories */
    }
  }

  const historyFile = await resolveHistoryFile(record);
  let recentSummary = historyFile
    ? readRecentSummaryFromHistory(historyFile, isManagedProvider(record.provider))
    : "";
  if (!recentSummary && typeof record.preview === "string" && record.preview.trim()) {
    recentSummary = truncateUtf8(scrubHandoffText(record.preview), MAX_RECENT_SUMMARY_BYTES);
  }

  const renderedTodo = renderTodoContext({
    cwd,
    sessionId: record.id,
    gitRepoName: gitWorkspace?.repo_name,
    userIntent: `${title}\n${recentSummary.slice(0, 400)}`.trim(),
  });
  const todoContext =
    renderedTodo && renderedTodo.mode !== "pointer" ? renderedTodo.rendered : undefined;

  const suggestedPrompt = buildSuggestedPrompt({
    sessionId: record.id,
    title,
    provider: record.provider,
    ...(cwd ? { cwd } : {}),
    ...(gitWorkspace ? { gitWorkspace } : {}),
    ...(gitStatusSummary ? { gitStatusSummary } : {}),
    ...(gitDiffStat ? { gitDiffStat } : {}),
    recentSummary,
    ...(todoContext ? { todoContext } : {}),
  });

  return enforceBriefBudget({
    session_id: record.id,
    title,
    provider: record.provider,
    ...(cwd ? { cwd } : {}),
    ...(gitWorkspace ? { git_workspace: gitWorkspace } : {}),
    ...(gitStatusSummary ? { git_status_summary: gitStatusSummary } : {}),
    ...(gitDiffStat ? { git_diff_stat: gitDiffStat } : {}),
    recent_summary: recentSummary,
    suggested_prompt: suggestedPrompt,
    captured_ms: Date.now(),
  });
}
