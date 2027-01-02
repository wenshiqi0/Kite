import {
  type BigIntStats,
  closeSync,
  constants,
  existsSync,
  fstatSync,
  lstatSync,
  openSync,
  readSync,
  realpathSync,
} from "node:fs";
import { join, resolve as resolvePath, sep } from "node:path";
import { fileURLToPath } from "node:url";
import {
  array,
  check,
  type Json,
  json,
  type Model,
  type NativeBlock,
  type NativeOptions,
  type ObjectValue,
  object,
  optionalString,
  parse,
  RUNTIME_DEFAULTS,
  type SessionSetting,
  string,
  UUID,
} from "@kite/protocol";
import { home, sleep } from "@kite/runtime";
import { RpcTimeoutError } from "@kite/runtime/rpc";
import { optionalObject } from "@kite/runtime/socket";
import {
  type AntigravityCatalogSnapshot,
  antigravityToolPermissionSetting,
  isHarnessStateDirManaged,
  normalizeAntigravityCwd,
  writeAntigravityCatalogCache,
  writeAntigravitySkillsCache,
} from "../antigravity-catalog";
import {
  capturePinnedCwdIdentity,
  type PinnedCwdIdentity,
  RECOVERY_CONTEXT_OPEN,
  verifyPinnedCwdIdentity,
} from "../harness-recovery";
import {
  antigravityMcpServers,
  antigravitySessionMeta,
  antigravitySystemPromptAppendSupported,
  isKiteTodoContextBlock,
} from "../kite-context";
import { permissionValues } from "../permissions";
import { AcpAdapter, sanitizedProxyEnv } from "./acp";

export const ANTIGRAVITY_INITIALIZATION_TIMEOUT_MS = 60_000;
const SESSION_LIST_TIMEOUT_MS = 20_000;
const USAGE_TIMEOUT_MS = 20_000;
const SKIP_PERMISSIONS = "--dangerously-skip-permissions";
const COMMAND_WAIT_MS = 400;
const MAX_COMMANDS = 512;
const MCP_OUTPUT_PREVIEW_BYTES = 16 * 1024;
const TRANSCRIPT_TAIL_WINDOWS = [64 * 1024, 512 * 1024, 4 * 1024 * 1024] as const;
const MAX_TRANSCRIPT_DELTA_BYTES = 4 * 1024 * 1024;
const TRANSCRIPT_SETTLE_POLLS = 6;
const TRANSCRIPT_SETTLE_STEP_MS = 25;
const THINKING_LEVEL_ORDER = new Map(
  ["low", "medium", "high", "xhigh", "max"].map((level, index) => [level, index]),
);

const SAFE_UPSTREAM_NETWORK_ERROR =
  "Antigravity upstream network error; inspect the conversation before retrying";
const SAFE_UPSTREAM_TIMEOUT_ERROR =
  "Antigravity upstream request timed out; inspect the conversation before retrying";
const SAFE_UPSTREAM_QUOTA_ERROR =
  "Antigravity upstream quota or capacity limit reached; inspect the conversation before retrying";
const SAFE_UPSTREAM_GENERIC_ERROR =
  "Antigravity upstream request failed; inspect the conversation before retrying";

export class AntigravityUpstreamError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "AntigravityUpstreamError";
  }
}

export interface AntigravityTranscriptBaseline {
  brainRoots: Array<{ path: string; dev: bigint; ino: bigint }>;
  path: string | null;
  dev: bigint | null;
  ino: bigint | null;
  size: number;
  lastStepIndex: number | null;
}

export interface AntigravityTranscriptInspection {
  status: "none" | "ok" | "upstream_error" | "cancelled";
  errorMessage?: string;
  terminalType?: string;
  settled?: boolean;
}

function candidateAntigravityAppDataDirs(env: NodeJS.ProcessEnv = process.env): string[] {
  const seen = new Set<string>();
  const dirs: string[] = [];
  const add = (dir: string | undefined) => {
    if (!dir) return;
    const resolved = resolvePath(dir);
    if (seen.has(resolved) || !existsSync(join(resolved, "brain"))) return;
    seen.add(resolved);
    dirs.push(resolved);
  };
  add(env.KITE_ANTIGRAVITY_DATA_DIR);
  add(env.ANTIGRAVITY_CLI_DATA_DIR);
  add(env.ANTIGRAVITY_APP_DATA_DIR);
  add(join(home(), ".gemini", "antigravity-cli"));
  return dirs;
}

interface VerifiedBrainDir {
  path: string;
  dev: bigint;
  ino: bigint;
}

interface VerifiedTranscriptCandidate {
  brainPath: string;
  brainDev: bigint;
  brainIno: bigint;
  path: string;
  dev: bigint;
  ino: bigint;
}

interface OpenedVerifiedTranscript {
  brainPath: string;
  brainDev: bigint;
  brainIno: bigint;
  path: string;
  fd: number;
  stat: BigIntStats;
}

function verifiedBrainDir(appData: string): VerifiedBrainDir | null {
  try {
    const appDataReal = realpathSync(appData);
    const appDataStat = lstatSync(appDataReal);
    if (appDataStat.isSymbolicLink() || !appDataStat.isDirectory()) return null;
    const brainPath = join(appDataReal, "brain");
    const brainStat = lstatSync(brainPath, { bigint: true });
    if (brainStat.isSymbolicLink() || !brainStat.isDirectory()) return null;
    const brainReal = realpathSync(brainPath);
    if (brainReal !== brainPath) return null;
    return { path: brainReal, dev: brainStat.dev, ino: brainStat.ino };
  } catch {
    return null;
  }
}

function verifiedTranscriptCandidate(
  appData: string,
  sessionId: string,
  fileName: "transcript_full.jsonl" | "transcript.jsonl",
): VerifiedTranscriptCandidate | null {
  try {
    const brain = verifiedBrainDir(appData);
    if (!brain) return null;
    const prefix = brain.path.endsWith(sep) ? brain.path : `${brain.path}${sep}`;
    let current = brain.path;
    for (const segment of [sessionId, ".system_generated", "logs"]) {
      current = join(current, segment);
      const dirStat = lstatSync(current);
      if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) return null;
    }
    const targetPath = join(current, fileName);
    const fileStat = lstatSync(targetPath, { bigint: true });
    if (fileStat.isSymbolicLink() || !fileStat.isFile()) return null;
    const real = realpathSync(targetPath);
    if (real !== targetPath || !real.startsWith(prefix)) return null;
    return {
      brainPath: brain.path,
      brainDev: brain.dev,
      brainIno: brain.ino,
      path: real,
      dev: fileStat.dev,
      ino: fileStat.ino,
    };
  } catch {
    return null;
  }
}

function openVerifiedAntigravityTranscript(
  sessionId: string,
  env: NodeJS.ProcessEnv = process.env,
): OpenedVerifiedTranscript | null {
  if (!UUID.test(sessionId)) return null;
  for (const appData of candidateAntigravityAppDataDirs(env)) {
    for (const fileName of ["transcript_full.jsonl", "transcript.jsonl"] as const) {
      const candidate = verifiedTranscriptCandidate(appData, sessionId, fileName);
      if (!candidate) continue;
      let fd = -1;
      try {
        fd = openSync(
          candidate.path,
          constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK,
        );
        const stat = fstatSync(fd, { bigint: true });
        if (!stat.isFile() || stat.dev !== candidate.dev || stat.ino !== candidate.ino) {
          closeSync(fd);
          fd = -1;
          continue;
        }
        const rechecked = verifiedTranscriptCandidate(appData, sessionId, fileName);
        if (
          !rechecked ||
          rechecked.brainPath !== candidate.brainPath ||
          rechecked.brainDev !== candidate.brainDev ||
          rechecked.brainIno !== candidate.brainIno ||
          rechecked.path !== candidate.path ||
          rechecked.dev !== stat.dev ||
          rechecked.ino !== stat.ino
        ) {
          closeSync(fd);
          fd = -1;
          continue;
        }
        return {
          brainPath: candidate.brainPath,
          brainDev: candidate.brainDev,
          brainIno: candidate.brainIno,
          path: candidate.path,
          fd,
          stat,
        };
      } catch {
        if (fd >= 0) {
          try {
            closeSync(fd);
          } catch {
            /* ignore close errors */
          }
        }
      }
    }
  }
  return null;
}

export function locateAntigravityTranscript(
  sessionId: string,
  env: NodeJS.ProcessEnv = process.env,
): string | null {
  if (!UUID.test(sessionId)) return null;
  for (const appData of candidateAntigravityAppDataDirs(env)) {
    for (const fileName of ["transcript_full.jsonl", "transcript.jsonl"] as const) {
      const verified = verifiedTranscriptCandidate(appData, sessionId, fileName);
      if (verified) return verified.path;
    }
  }
  return null;
}

function parseStepLines(text: string): ObjectValue[] {
  const steps: ObjectValue[] = [];
  for (const line of text.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed) continue;
    try {
      const parsed = JSON.parse(trimmed) as unknown;
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        steps.push(parsed as ObjectValue);
      }
    } catch {
      /* ignore truncated or partial JSONL lines */
    }
  }
  return steps;
}

function readRangeSync(fd: number, start: number, length: number): Buffer {
  if (length <= 0) return Buffer.alloc(0);
  const buf = Buffer.allocUnsafe(length);
  let offset = 0;
  while (offset < length) {
    const n = readSync(fd, buf, offset, length - offset, start + offset);
    if (n <= 0) break;
    offset += n;
  }
  return buf.subarray(0, offset);
}

function readLastStepIndex(fd: number, fileSize: number): number | null {
  if (fileSize <= 0) return null;
  for (const windowBytes of TRANSCRIPT_TAIL_WINDOWS) {
    const start = Math.max(0, fileSize - windowBytes);
    let chunk = readRangeSync(fd, start, fileSize - start);
    if (start > 0) {
      const firstNl = chunk.indexOf(0x0a);
      if (firstNl < 0) continue;
      chunk = chunk.subarray(firstNl + 1);
    }
    const steps = parseStepLines(chunk.toString("utf8"));
    for (let i = steps.length - 1; i >= 0; i--) {
      const idx = steps[i]?.step_index;
      if (typeof idx === "number" && Number.isInteger(idx)) return idx;
    }
    if (start === 0) break;
  }
  return null;
}

export function captureAntigravityTranscriptBaseline(
  sessionId: string,
  env: NodeJS.ProcessEnv = process.env,
): AntigravityTranscriptBaseline {
  const opened = openVerifiedAntigravityTranscript(sessionId, env);
  if (!opened) {
    const brainRoots: VerifiedBrainDir[] = [];
    for (const appData of candidateAntigravityAppDataDirs(env)) {
      const brain = verifiedBrainDir(appData);
      if (brain) brainRoots.push(brain);
    }
    return {
      brainRoots,
      path: null,
      dev: null,
      ino: null,
      size: 0,
      lastStepIndex: null,
    };
  }
  const pinnedRoot = {
    path: opened.brainPath,
    dev: opened.brainDev,
    ino: opened.brainIno,
  };
  try {
    const size = Number(opened.stat.size);
    return {
      brainRoots: [pinnedRoot],
      path: opened.path,
      dev: opened.stat.dev,
      ino: opened.stat.ino,
      size,
      lastStepIndex: readLastStepIndex(opened.fd, size),
    };
  } catch {
    return {
      brainRoots: [pinnedRoot],
      path: null,
      dev: null,
      ino: null,
      size: 0,
      lastStepIndex: null,
    };
  } finally {
    try {
      closeSync(opened.fd);
    } catch {
      /* ignore close errors */
    }
  }
}

function classifyUpstreamErrorMessage(step: ObjectValue): string {
  const code = typeof step.error_code === "number" ? step.error_code : undefined;
  const raw = optionalString(step.error);
  if (code === 8 || /RESOURCE_EXHAUSTED|quota|\b429\b|capacity|rate.?limit/i.test(raw)) {
    return SAFE_UPSTREAM_QUOTA_ERROR;
  }
  if (code === 4 || /deadline exceeded|idle timeout|timed out/i.test(raw)) {
    return SAFE_UPSTREAM_TIMEOUT_ERROR;
  }
  if (
    /TLS handshake|net\/http|read tcp|dial tcp|connection reset|bad record MAC|unexpected EOF|stream reading error|network/i.test(
      raw,
    )
  ) {
    return SAFE_UPSTREAM_NETWORK_ERROR;
  }
  return SAFE_UPSTREAM_GENERIC_ERROR;
}

function lastNonEmptyLine(text: string): string {
  const lines = text.split(/\r?\n/);
  for (let i = lines.length - 1; i >= 0; i--) {
    const trimmed = lines[i]?.trim() ?? "";
    if (trimmed) return trimmed;
  }
  return "";
}

export function inspectAntigravityTurnTranscript(
  sessionId: string,
  baseline: AntigravityTranscriptBaseline,
  env: NodeJS.ProcessEnv = process.env,
  expectedAssistantText?: string,
): AntigravityTranscriptInspection {
  const opened = openVerifiedAntigravityTranscript(sessionId, env);
  if (!opened) return { status: "none" };
  try {
    if (
      baseline.brainRoots.length > 0 &&
      !baseline.brainRoots.some(
        (root) =>
          root.path === opened.brainPath &&
          root.dev === opened.brainDev &&
          root.ino === opened.brainIno,
      )
    ) {
      // Reject cross-root brain directory replacement during an active turn.
      return { status: "none" };
    }
    const { fd, path, stat } = opened;
    const size = Number(stat.size);
    const sameFile =
      baseline.path === path && baseline.dev === stat.dev && baseline.ino === stat.ino;
    if (sameFile && size <= baseline.size) {
      // No new transcript data was appended during this turn; never attribute an older error.
      return { status: "none" };
    }
    const baseOffset = sameFile && size > baseline.size ? baseline.size : 0;
    const start = Math.max(baseOffset, size - MAX_TRANSCRIPT_DELTA_BYTES);
    let chunk = readRangeSync(fd, start, size - start);
    if (start > 0) {
      let alignedAtLineStart = false;
      if (start === baseOffset && baseOffset > 0) {
        const prevByte = readRangeSync(fd, start - 1, 1);
        alignedAtLineStart = prevByte.length === 1 && prevByte[0] === 0x0a;
      }
      if (!alignedAtLineStart) {
        const firstNl = chunk.indexOf(0x0a);
        if (firstNl < 0) return { status: "none" };
        chunk = chunk.subarray(firstNl + 1);
      }
    }
    const parsed = parseStepLines(chunk.toString("utf8"));
    const baseStepIndex = baseline.lastStepIndex;
    const newSteps =
      baseStepIndex === null
        ? parsed
        : parsed.filter(
            (step) =>
              typeof step.step_index !== "number" ||
              !Number.isInteger(step.step_index) ||
              step.step_index > baseStepIndex,
          );
    let terminal = newSteps.at(-1);
    if (!terminal) return { status: "none" };
    // Pick the terminal step of this turn (highest step_index when present, else last line).
    let highestIndex =
      typeof terminal.step_index === "number" && Number.isInteger(terminal.step_index)
        ? terminal.step_index
        : Number.NEGATIVE_INFINITY;
    for (const step of newSteps) {
      if (typeof step.step_index === "number" && Number.isInteger(step.step_index)) {
        if (step.step_index >= highestIndex) {
          highestIndex = step.step_index;
          terminal = step;
        }
      }
    }
    const terminalSource = optionalString(terminal.source);
    const terminalType = optionalString(terminal.type);
    const terminalStatus = optionalString(terminal.status).toUpperCase();
    const errorCode = typeof terminal.error_code === "number" ? terminal.error_code : undefined;
    if (terminalStatus === "CANCELED" || terminalStatus === "CANCELLED" || errorCode === 1) {
      return { status: "cancelled", terminalType, settled: true };
    }
    if (
      (terminalSource === "SYSTEM" && terminalType === "ERROR_MESSAGE") ||
      (terminalSource === "MODEL" &&
        terminalType === "PLANNER_RESPONSE" &&
        terminalStatus === "ERROR")
    ) {
      return {
        status: "upstream_error",
        errorMessage: classifyUpstreamErrorMessage(terminal),
        terminalType,
        settled: true,
      };
    }
    const hasToolCalls = Array.isArray(terminal.tool_calls) && terminal.tool_calls.length > 0;
    const isFinalModelStep =
      terminalSource === "MODEL" &&
      (terminalType === "PLANNER_RESPONSE" || terminalType === "GENERIC") &&
      terminalStatus === "DONE" &&
      !hasToolCalls;
    const streamedTail = expectedAssistantText ? lastNonEmptyLine(expectedAssistantText) : "";
    const terminalContent = optionalString(terminal.content);
    const settled = isFinalModelStep && (!streamedTail || terminalContent.includes(streamedTail));
    return { status: "ok", terminalType, settled };
  } catch {
    return { status: "none" };
  } finally {
    try {
      closeSync(opened.fd);
    } catch {
      /* ignore close errors */
    }
  }
}

interface AntigravitySkill {
  name: string;
  description: string;
  path: string;
  enabled: true;
}

function validCommandName(name: string): boolean {
  if (!name || name.length > 256) return false;
  for (const ch of name) {
    const code = ch.charCodeAt(0);
    if (code <= 32 || code === 127) return false;
  }
  return true;
}

function parseCommands(value: Json | undefined): AntigravitySkill[] {
  const seen = new Set<string>();
  const skills: AntigravitySkill[] = [];
  for (const entry of array(value ?? [])) {
    if (skills.length >= MAX_COMMANDS) break;
    const row = object(entry);
    const name = optionalString(row.name).trim();
    if (!validCommandName(name) || seen.has(name)) continue;
    seen.add(name);
    skills.push({
      name,
      description: optionalString(row.description).trim(),
      path: `/${name}`,
      enabled: true,
    });
  }
  return skills;
}

function extractEffortLabel(name: string): string | undefined {
  const match = /\(([^()]+)\)\s*$/.exec(name.trim());
  return match?.[1]?.trim() || undefined;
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

export function promptForAntigravity(blocks: NativeBlock[]): NativeBlock[] {
  return promptWithSkills(blocks).map((block) =>
    block.type === "text" ? { ...block, text: unwrapQuestionReply(block.text) } : block,
  );
}

function formatByteSize(bytes: number): string {
  if (bytes >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MiB`;
  if (bytes >= 1024) return `${(bytes / 1024).toFixed(1)} KiB`;
  return `${bytes} B`;
}

function trimIncompleteUtf8(buf: Buffer): Buffer {
  const end = buf.length;
  let index = end - 1;
  while (index >= 0 && index >= end - 4) {
    const byte = buf[index];
    if (byte === undefined || (byte & 0xc0) !== 0x80) break;
    index--;
  }
  if (index < 0) return buf;
  const lead = buf[index];
  if (lead === undefined) return buf;
  const expected =
    (lead & 0x80) === 0
      ? 1
      : (lead & 0xe0) === 0xc0
        ? 2
        : (lead & 0xf0) === 0xe0
          ? 3
          : (lead & 0xf8) === 0xf0
            ? 4
            : 1;
  return index + expected > end ? buf.subarray(0, index) : buf;
}

function spilledToolOutputPath(block: ObjectValue): string | undefined {
  if (block.type !== "resource_link") return undefined;
  const uri = optionalString(block.uri).trim();
  if (!uri.startsWith("file:")) return undefined;
  let path: string;
  try {
    path = fileURLToPath(uri);
  } catch {
    return undefined;
  }
  const name = optionalString(block.name || block.title).trim();
  if (
    name === "mcp_tool_output" ||
    /(?:^|\/)\.system_generated\/steps\/\d+\/output\.txt$/i.test(path.replaceAll("\\", "/"))
  ) {
    return path;
  }
  return undefined;
}

function previewSpilledToolOutput(
  filePath: string,
  name: string,
  maxBytes = MCP_OUTPUT_PREVIEW_BYTES,
): ObjectValue {
  try {
    const fd = openSync(filePath, "r");
    try {
      const info = fstatSync(fd);
      if (!info.isFile()) {
        return {
          type: "text",
          text: `[MCP tool output unavailable (${name || "output"}): ${filePath}]`,
          _kite_literal: true,
        };
      }
      if (info.size === 0) return { type: "text", text: "", _kite_literal: true };
      const limit = Math.min(info.size, maxBytes);
      const buffer = Buffer.allocUnsafe(limit);
      let offset = 0;
      while (offset < limit) {
        const read = readSync(fd, buffer, offset, limit - offset, offset);
        if (read <= 0) break;
        offset += read;
      }
      const chunk = buffer.subarray(0, offset);
      if (chunk.includes(0)) {
        return {
          type: "text",
          text: `[MCP tool output (binary, ${formatByteSize(info.size)}): ${filePath}]`,
          _kite_literal: true,
        };
      }
      if (info.size > offset) {
        const safe = trimIncompleteUtf8(chunk);
        const preview = safe.toString("utf8");
        return {
          type: "text",
          text: `${preview}\n\n[output truncated: showing first ${formatByteSize(safe.length)} of ${formatByteSize(info.size)}; full file: ${filePath}]`,
          _kite_literal: true,
        };
      }
      return { type: "text", text: chunk.toString("utf8"), _kite_literal: true };
    } finally {
      closeSync(fd);
    }
  } catch {
    return {
      type: "text",
      text: `[MCP tool output unavailable (${name || "output"}): ${filePath}]`,
      _kite_literal: true,
    };
  }
}

export function projectAntigravityToolContent(
  blocks: ObjectValue[],
  maxBytes = MCP_OUTPUT_PREVIEW_BYTES,
): ObjectValue[] {
  return blocks.map((block) => {
    const spilled = spilledToolOutputPath(block);
    if (!spilled) return block;
    return previewSpilledToolOutput(
      spilled,
      optionalString(block.name || block.title).trim(),
      maxBytes,
    );
  });
}

function promptWithSkills(blocks: NativeBlock[]): NativeBlock[] {
  const skills = blocks.filter(
    (block): block is Extract<NativeBlock, { type: "skill" }> => block.type === "skill",
  );
  if (!skills.length) return blocks;
  const mentions = skills.map((skill) => `$${skill.name}`).join(" ");
  const slashMentions = skills.map((skill) => `/${skill.name}`).join(" ");
  let rewritten = false;
  const output: NativeBlock[] = [];
  for (const block of blocks) {
    if (block.type === "skill") continue;
    if (
      !rewritten &&
      block.type === "text" &&
      !block.text.startsWith(RECOVERY_CONTEXT_OPEN) &&
      !isKiteTodoContextBlock(block.text)
    ) {
      rewritten = true;
      if (block.text === mentions) {
        output.push({ type: "text", text: slashMentions });
        continue;
      }
      if (block.text.startsWith(`${mentions}\n\n`)) {
        output.push({
          type: "text",
          text: `${slashMentions}\n\n${block.text.slice(mentions.length + 2)}`,
        });
        continue;
      }
      output.push({
        type: "text",
        text: block.text.trim() ? `${slashMentions}\n\n${block.text}` : slashMentions,
      });
      continue;
    }
    output.push(block);
  }
  if (!rewritten) output.unshift({ type: "text", text: slashMentions });
  return output;
}

function permissionCommand(command: string[], turbo: boolean): string[] {
  return [
    ...command.filter((arg) => arg !== SKIP_PERMISSIONS),
    ...(turbo ? [SKIP_PERMISSIONS] : []),
  ];
}

function usageCommand(command: string[]): string[] {
  return [
    ...command.filter((arg) => arg !== "acp" && arg !== SKIP_PERMISSIONS),
    "-p",
    "/usage",
    "--output-format",
    "json",
  ];
}

function windowDurationMins(window: string): number | undefined {
  const value = window.trim().toLowerCase();
  if (value === "weekly") return 7 * 24 * 60;
  if (value === "daily") return 24 * 60;
  const hours = /^(\d+)h$/.exec(value);
  if (hours) return Number(hours[1]) * 60;
  const days = /^(\d+)d$/.exec(value);
  if (days) return Number(days[1]) * 24 * 60;
  const minutes = /^(\d+)m$/.exec(value);
  if (minutes) return Number(minutes[1]);
  return undefined;
}

function resetSeconds(resetTime: string): number | undefined {
  if (!resetTime) return undefined;
  const ms = Date.parse(resetTime);
  if (!Number.isFinite(ms) || ms <= 0) return undefined;
  return Math.floor(ms / 1000);
}

function groupId(name: string, bucketIds: string[]): string {
  for (const raw of bucketIds) {
    const trimmed = raw.replace(/-(?:weekly|daily|\d+[hdm])$/i, "").trim();
    if (trimmed) return trimmed;
  }
  const slug = name
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
  return slug || "antigravity";
}

function unavailableReason(message: string): "unsupportedAuth" | "noAccount" | undefined {
  if (/gemini api key|not available with/i.test(message)) return "unsupportedAuth";
  if (/not logged in|authentication required|sign in|unauthenticated/i.test(message))
    return "noAccount";
  return undefined;
}

function decodeUsageResponse(stdout: string, stderr: string, code: number): ObjectValue {
  const trimmed = stdout.trim();
  let payload: ObjectValue | undefined;
  if (trimmed) {
    try {
      payload = object(parse(trimmed));
    } catch {
      /* handled below */
    }
  }
  const errorText = optionalString(payload?.error) || stderr.trim();
  if (code !== 0 || payload?.status === "ERROR") {
    const unavailable = unavailableReason(errorText);
    if (unavailable) return { rateLimits: {}, unavailable };
    throw new Error("Antigravity quota read failed");
  }
  check(payload && payload.status === "SUCCESS", "invalid Antigravity quota response");
  const command = object(payload.command);
  check(command.name === "usage", "unexpected Antigravity quota command");
  const data = object(command.data);
  const groups = array(data.groups ?? []).map(object);
  check(groups.length <= 64, "Antigravity quota groups exceed limit");
  const buckets: ObjectValue[] = [];
  for (const group of groups) {
    const name = optionalString(group.name).trim();
    const rawBuckets = array(group.buckets ?? []).map(object);
    check(rawBuckets.length <= 32, "Antigravity quota buckets exceed limit");
    const parsed = rawBuckets
      .map((row) => {
        const id = optionalString(row.id).trim();
        const label = optionalString(row.name).trim();
        const window = optionalString(row.window).trim();
        const resetTime = optionalString(row.reset_time).trim();
        let fraction: number;
        if (typeof row.remaining_fraction === "number") {
          fraction = row.remaining_fraction;
        } else if (row.remaining_fraction === undefined && (window || resetTime || id)) {
          // Go json omitempty drops remaining_fraction when the quota is exhausted (0).
          fraction = 0;
        } else {
          throw new Error("invalid Antigravity quota fraction");
        }
        check(
          Number.isFinite(fraction) && fraction >= 0 && fraction <= 1.001,
          "invalid Antigravity quota fraction",
        );
        const remaining = Math.round(Math.min(1, Math.max(0, fraction)) * 100);
        const duration = windowDurationMins(window);
        const resetsAt = resetSeconds(resetTime);
        return {
          id,
          label,
          exhausted: remaining === 0,
          duration: duration ?? Number.MAX_SAFE_INTEGER,
          window: {
            usedPercent: 100 - remaining,
            ...(duration === undefined ? {} : { windowDurationMins: duration }),
            ...(resetsAt === undefined ? {} : { resetsAt }),
          },
        };
      })
      .sort((a, b) => a.duration - b.duration);
    if (parsed.length === 0) continue;
    const baseId = groupId(
      name,
      parsed.map((item) => item.id),
    );
    for (let index = 0; index < parsed.length; index += 2) {
      const slice = parsed.slice(index, index + 2);
      const first = slice[0];
      const second = slice[1];
      if (!first) continue;
      const limitId = index === 0 ? baseId : `${baseId}-${index / 2 + 1}`;
      const limitName = name || first.label || limitId;
      const reached = slice.some((item) => item.exhausted);
      buckets.push({
        limitId,
        limitName,
        primary: first.window,
        ...(second ? { secondary: second.window } : {}),
        ...(reached ? { rateLimitReachedType: "quota_exhausted" } : {}),
      });
    }
  }
  return {
    rateLimits: buckets[0] ?? {},
    buckets,
  };
}

function readBoundedStream(
  stream: ReadableStream<Uint8Array>,
  limit: number,
): { promise: Promise<Buffer>; cancel: () => void } {
  const reader = stream.getReader();
  const promise = (async () => {
    const rows: Uint8Array[] = [];
    let count = 0;
    try {
      while (true) {
        const chunk = await reader.read();
        if (chunk.done) break;
        count += chunk.value.byteLength;
        check(count <= limit, "stream exceeds limit");
        rows.push(chunk.value);
      }
      return Buffer.concat(rows);
    } catch (error) {
      await reader.cancel().catch(() => {});
      throw error;
    } finally {
      reader.releaseLock();
    }
  })();
  void promise.catch(() => {});
  return {
    promise,
    cancel: () => {
      void reader.cancel().catch(() => {});
    },
  };
}

export async function readAntigravityUsage(
  command: string[],
  cwd: string,
  signal?: AbortSignal,
  timeoutMs = USAGE_TIMEOUT_MS,
): Promise<ObjectValue> {
  if (signal?.aborted) {
    throw new Error("Antigravity quota read aborted");
  }
  const child = Bun.spawn(usageCommand(command), {
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
    cwd,
    env: sanitizedProxyEnv(),
    detached: true,
  });
  const stdoutRead = readBoundedStream(child.stdout, 4 * 1024 * 1024);
  const stderrRead = readBoundedStream(child.stderr, 65536);

  const killGroupAndCloseStreams = () => {
    // Unconditionally signal the detached process group so descendants holding
    // stdout/stderr open after the direct child exits are terminated too.
    try {
      process.kill(-child.pid, "SIGKILL");
    } catch {
      /* ESRCH when process group already exited */
    }
    if (child.exitCode === null && child.signalCode === null) {
      try {
        child.kill("SIGKILL");
      } catch {
        /* child already exited */
      }
    }
    stdoutRead.cancel();
    stderrRead.cancel();
  };

  let rejectControl: ((error: Error) => void) | undefined;
  const controlPromise = new Promise<never>((_, reject) => {
    rejectControl = reject;
  });
  void controlPromise.catch(() => {});

  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    killGroupAndCloseStreams();
    rejectControl?.(new Error("Antigravity quota read timed out"));
  }, timeoutMs);

  const onAbort = () => {
    killGroupAndCloseStreams();
    rejectControl?.(new Error("Antigravity quota read aborted"));
  };
  signal?.addEventListener("abort", onAbort, { once: true });
  if (signal?.aborted) onAbort();

  const execution = Promise.all([stdoutRead.promise, stderrRead.promise, child.exited]);
  void execution.catch(() => {});

  try {
    const [stdout, stderr, code] = await Promise.race([execution, controlPromise]);
    if (signal?.aborted) {
      throw new Error("Antigravity quota read aborted");
    }
    if (timedOut) {
      throw new Error("Antigravity quota read timed out");
    }
    return decodeUsageResponse(stdout.toString(), stderr.toString(), code);
  } catch (error) {
    killGroupAndCloseStreams();
    throw error;
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", onAbort);
  }
}

function selection(row: ObjectValue): SessionSetting {
  check(row.type === "select", "invalid Antigravity configuration");
  const choices = array(row.options).map(object);
  const options = choices
    .flatMap((choice) => (choice.options ? array(choice.options).map(object) : [choice]))
    .map((choice) => ({ value: string(choice.value), name: string(choice.name) }));
  const currentValue = string(row.currentValue);
  check(
    options.length <= 512 && options.some((option) => option.value === currentValue),
    "invalid Antigravity configuration choices",
  );
  return { id: string(row.id), name: string(row.name), currentValue, options };
}

function modelCatalog(
  advertised: Json | undefined,
  models: SessionSetting,
  thinking: SessionSetting | undefined,
  image: boolean,
): Model[] {
  // ACP exposes all model/effort variants and the live effort selector for the current base model.
  const ids = models.options.map((row) => row.value).sort((a, b) => b.length - a.length);
  const variants = array(optionalObject(advertised).availableModels ?? []).map(object);
  check(variants.length <= 2048, "Antigravity model catalog exceeds limit");
  const efforts = new Map<string, Map<string, string>>();
  for (const row of variants) {
    const variant = string(row.modelId);
    const model = ids.find((id) => variant === id || variant.startsWith(`${id}-`));
    if (!model || model === variant) continue;
    const effort = variant.slice(model.length + 1);
    const levels = efforts.get(model) ?? new Map<string, string>();
    if (!levels.has(effort)) {
      levels.set(effort, extractEffortLabel(optionalString(row.name)) ?? effort);
    }
    efforts.set(model, levels);
  }
  const preferredDefault = (options: { value: string; name: string }[]): string => {
    for (const candidate of [thinking?.currentValue, "medium", "high"]) {
      if (candidate && options.some((option) => option.value === candidate)) return candidate;
    }
    return options[0]?.value ?? "";
  };
  return models.options.map((row) => {
    const isDefault = row.value === models.currentValue;
    const options = isDefault
      ? (thinking?.options ?? [])
      : [...(efforts.get(row.value) ?? [])].map(([value, name]) => ({ value, name }));
    return {
      model: row.value,
      displayName: row.name,
      description: "",
      hidden: false,
      isDefault,
      inputModalities: image ? ["text", "image"] : ["text"],
      // The variant catalog can list the default level first. The picker follows thinking depth.
      supportedReasoningEfforts: [...options]
        .sort(
          (a, b) =>
            (THINKING_LEVEL_ORDER.get(a.value) ?? THINKING_LEVEL_ORDER.size) -
            (THINKING_LEVEL_ORDER.get(b.value) ?? THINKING_LEVEL_ORDER.size),
        )
        .map(({ value, name }) => ({ reasoningEffort: value, description: name })),
      defaultReasoningEffort: isDefault
        ? (thinking?.currentValue ?? "")
        : preferredDefault(options),
    };
  });
}

export class Antigravity extends AcpAdapter {
  protected override readonly splitMessagesAtTools = true;
  private hasHistory = false;
  private turbo: boolean;
  private readonly sessionCwd: string;
  private readonly sessionCwdIdentity: PinnedCwdIdentity | undefined;
  private plan: string | undefined;
  private supportsLoad = false;
  private supportsSystemPromptAppend = false;
  private commandsBySession = new Map<string, AntigravitySkill[]>();
  private usageRequest: Promise<ObjectValue> | undefined;
  private closeController = new AbortController();
  private isNewSession = false;
  private initialCatalog: Omit<AntigravityCatalogSnapshot, "skills"> | undefined;
  private persistedSkillsJson = "";

  constructor(options: NativeOptions) {
    const saved = options.saved === undefined ? undefined : object(options.saved);
    const policy = saved?.toolPermission;
    check(
      policy === undefined || policy === "default" || policy === "turbo",
      "invalid tool permissions",
    );
    const turbo = options.inspect
      ? options.command.includes(SKIP_PERMISSIONS)
      : policy === undefined
        ? true
        : policy === "turbo";
    const pinnedIdentity = capturePinnedCwdIdentity(options.cwd);
    const normalizedCwd = pinnedIdentity?.cwd ?? normalizeAntigravityCwd(options.cwd);
    super(
      {
        ...options,
        cwd: normalizedCwd || options.cwd,
        command: permissionCommand(options.command, turbo),
      },
      null,
    );
    this.turbo = turbo;
    this.sessionCwd = normalizedCwd;
    this.sessionCwdIdentity = pinnedIdentity;
  }

  private verifySessionCwdIdentity(): void {
    if (!this.sessionCwdIdentity) return;
    verifyPinnedCwdIdentity(this.sessionCwdIdentity);
  }

  protected override verifyCwd(): void {
    this.verifySessionCwdIdentity();
  }

  async initialize(): Promise<this> {
    const deadline = performance.now() + ANTIGRAVITY_INITIALIZATION_TIMEOUT_MS;
    const remainingTime = () => {
      const remaining = deadline - performance.now();
      if (remaining <= 0) throw new RpcTimeoutError();
      return remaining;
    };
    try {
      this.checkCancellation();
      this.session = "";
      this.commandsBySession.clear();
      this.isNewSession = false;
      this.initialCatalog = undefined;
      this.persistedSkillsJson = "";
      const hello = await this.handshake("Antigravity ACP Server");
      this.checkCancellation();
      const caps = object(hello.agentCapabilities),
        sessions = object(caps.sessionCapabilities);
      check(sessions.list && sessions.resume, "Antigravity ACP session capabilities unavailable");
      this.supportsLoad = caps.loadSession === true || Boolean(sessions.load);
      this.supportsSystemPromptAppend = antigravitySystemPromptAppendSupported(caps);
      this.verifySessionCwdIdentity();
      if (this.options.inspect) {
        // initialize succeeds when signed out. Listing checks the CLI's auth without starting a turn.
        await this.list();
        return this;
      }
      const saved = this.options.saved === undefined ? undefined : object(this.options.saved);
      const sessionId = saved && string(saved.sessionId);
      if (sessionId !== undefined) check(UUID.test(sessionId), "invalid Antigravity session ID");
      const listed = sessionId ? await this.listed(sessionId) : false;
      this.checkCancellation();
      const useLoad = Boolean(
        sessionId && saved?.hasHistory === true && !listed && this.supportsLoad,
      );
      // agy without session/load can resume an unknown ID as an empty session.
      // When session/load is available, use it to verify and recover sessions evicted from session/list.
      check(
        saved?.hasHistory !== true || listed || useLoad,
        "saved Antigravity session is missing",
      );
      this.verifySessionCwdIdentity();
      const method = useLoad ? "session/load" : sessionId ? "session/resume" : "session/new";
      this.isNewSession = method === "session/new";
      const meta = antigravitySessionMeta(this.supportsSystemPromptAppend, {
        cwd: this.options.cwd,
        sessionId: this.options.sessionId,
      });
      const result = object(
        await this.rpc.call(
          method,
          json({
            cwd: this.options.cwd,
            mcpServers: antigravityMcpServers(process.env, { command: this.options.command }),
            ...(sessionId ? { sessionId } : {}),
            ...(meta ? { _meta: meta } : {}),
          }),
          remainingTime(),
        ),
      );
      this.checkCancellation();
      const id =
        useLoad && result.sessionId === undefined ? string(sessionId) : string(result.sessionId);
      check(UUID.test(id) && (!sessionId || id === sessionId), "Antigravity session ID mismatch");
      this.session = id;
      this.readConfig(result.configOptions);
      const preferred = RUNTIME_DEFAULTS.providers.antigravity;
      if (method === "session/new" && preferred) {
        if (this.setting("model")?.options.some((option) => option.value === preferred.model)) {
          await this.select("model", preferred.model, remainingTime());
          this.checkCancellation();
          if (
            preferred.effort &&
            this.setting("thought_level")?.options.some(
              (option) => option.value === preferred.effort,
            )
          ) {
            await this.select("thought_level", preferred.effort, remainingTime());
            this.checkCancellation();
          }
        }
      }
      const model = this.setting("model");
      check(model, "Antigravity model catalog unavailable");
      this.plan =
        optionalString(
          optionalObject(optionalObject(optionalObject(result._meta).antigravity).tier).name,
        ).trim() || undefined;
      this.models = modelCatalog(
        result.models,
        model,
        this.setting("thought_level"),
        optionalObject(caps.promptCapabilities).image === true,
      );
      this.checkCancellation();
      if (this.isNewSession) {
        const mode = this.setting("mode");
        this.initialCatalog = {
          models: this.models.map((item) => ({
            ...item,
            inputModalities: [...item.inputModalities],
            supportedReasoningEfforts: item.supportedReasoningEfforts.map((entry) => ({
              ...entry,
            })),
          })),
          currentModel: this.currentModel,
          currentEffort: this.currentEffort,
          ...(mode
            ? {
                mode: {
                  ...mode,
                  options: mode.options.map((option) => ({ ...option })),
                },
              }
            : {}),
          ...(this.plan ? { plan: this.plan } : {}),
        };
        const skills = this.commandsBySession.get(this.session) ?? [];
        this.persistInitialCatalogCache(skills);
      }
      check(!this.closeController.signal.aborted, "Antigravity adapter closed");
      this.persist(listed || useLoad);
      return this;
    } catch (error) {
      this.close();
      this.checkCancellation();
      throw error;
    }
  }

  private persistInitialCatalogCache(skills: AntigravitySkill[]): void {
    if (!this.initialCatalog || !isHarnessStateDirManaged(this.options.stateDir)) return;
    try {
      this.verifySessionCwdIdentity();
    } catch {
      return;
    }
    writeAntigravityCatalogCache(
      this.options.command,
      {
        ...this.initialCatalog,
        ...(skills.length > 0 ? { skills } : {}),
      },
      process.env,
      this.sessionCwd,
      this.sessionCwdIdentity,
    );
    if (skills.length > 0) {
      this.persistedSkillsJson = JSON.stringify(skills);
    }
  }

  protected override onUpdate(update: ObjectValue, sessionId: string): void {
    if (update.sessionUpdate === "available_commands_update") {
      const skills = parseCommands(update.availableCommands);
      this.commandsBySession.set(sessionId, skills);
      if (
        this.isNewSession &&
        this.initialCatalog &&
        skills.length > 0 &&
        sessionId === this.session &&
        isHarnessStateDirManaged(this.options.stateDir)
      ) {
        try {
          this.verifySessionCwdIdentity();
        } catch {
          return;
        }
        const encoded = JSON.stringify(skills);
        if (encoded !== this.persistedSkillsJson) {
          writeAntigravitySkillsCache(
            this.options.command,
            skills,
            process.env,
            this.sessionCwd,
            this.sessionCwdIdentity,
          );
          this.persistedSkillsJson = encoded;
        }
      }
    }
  }

  private async list(cursor = "", timeout = SESSION_LIST_TIMEOUT_MS): Promise<ObjectValue> {
    const result = object(
      await this.rpc.call(
        "session/list",
        { cwd: this.options.cwd, ...(cursor ? { cursor } : {}) },
        timeout,
      ),
    );
    array(result.sessions);
    return result;
  }
  private async listed(sessionId: string, respectCancellation = true): Promise<boolean> {
    const deadline = performance.now() + SESSION_LIST_TIMEOUT_MS;
    let cursor = "";
    for (let page = 0; page < 20; page++) {
      if (respectCancellation) this.checkCancellation();
      const remaining = deadline - performance.now();
      if (remaining <= 0) return false;
      const result = await this.list(cursor, remaining);
      if (array(result.sessions).some((row) => object(row).sessionId === sessionId)) return true;
      const next = optionalString(result.nextCursor);
      if (!next || next === cursor) return false;
      cursor = next;
    }
    return false;
  }
  private persist(restorable: boolean): void {
    if (this.closeController.signal.aborted) return;
    this.hasHistory ||= restorable;
    const saved = {
      sessionId: this.session,
      hasHistory: this.hasHistory,
      restorable,
      toolPermission: this.turbo ? "turbo" : "default",
    };
    this.options.saved = saved;
    this.options.persist(saved);
  }

  private setting(id: string): SessionSetting | undefined {
    const row = this.config.find((value) => value.id === id);
    return row && selection(row);
  }
  override get settings(): SessionSetting[] {
    const mode = this.setting("mode");
    return [...(mode ? [mode] : []), antigravityToolPermissionSetting(this.turbo)];
  }
  async account(): Promise<ObjectValue> {
    return {
      account: { type: "antigravity", ...(this.plan ? { planType: this.plan } : {}) },
      requiresOpenaiAuth: false,
    };
  }
  async rateLimits(): Promise<ObjectValue> {
    this.verifySessionCwdIdentity();
    if (!this.usageRequest) {
      this.usageRequest = readAntigravityUsage(
        this.options.command,
        this.options.cwd,
        this.closeController.signal,
      ).finally(() => {
        this.usageRequest = undefined;
      });
    }
    return this.usageRequest;
  }
  async skills(cwds: string[]): Promise<ObjectValue> {
    this.verifySessionCwdIdentity();
    const matchesSession = cwds.map((cwd) => {
      if (!this.sessionCwdIdentity) {
        return normalizeAntigravityCwd(cwd) === this.sessionCwd;
      }
      const target = capturePinnedCwdIdentity(cwd);
      return (
        target !== undefined &&
        target.cwd === this.sessionCwdIdentity.cwd &&
        target.dev === this.sessionCwdIdentity.dev &&
        target.ino === this.sessionCwdIdentity.ino &&
        target.birthtimeNs === this.sessionCwdIdentity.birthtimeNs
      );
    });
    if (this.session && !this.commandsBySession.has(this.session) && matchesSession.some(Boolean)) {
      const deadline = performance.now() + COMMAND_WAIT_MS;
      while (
        this.session &&
        !this.commandsBySession.has(this.session) &&
        performance.now() < deadline
      ) {
        await sleep(25);
      }
      this.verifySessionCwdIdentity();
    }
    const items = (this.session ? this.commandsBySession.get(this.session) : undefined) ?? [];
    return {
      data: cwds.map((cwd, index) => ({
        cwd,
        skills: matchesSession[index] ? items.map((item) => ({ ...item })) : [],
        errors: matchesSession[index]
          ? []
          : [{ message: "skills are only available for the session working directory" }],
      })),
    };
  }
  override async configure(values: Record<string, string>): Promise<void> {
    this.checkCancellation();
    const selected = permissionValues(values, this.settings);
    const mode = selected.mode ?? this.setting("mode")?.currentValue;
    if (
      selected.tool_permission !== undefined &&
      (selected.tool_permission === "turbo") !== this.turbo
    ) {
      // agy exposes this policy as a launch flag, not an ACP config option. Resume
      // the same native conversation between turns; never approve pending requests.
      const previousTurbo = this.turbo;
      const turbo = selected.tool_permission === "turbo";
      await this.withCancelAbort(async () => {
        try {
          this.checkCancellation();
          this.verifySessionCwdIdentity();
          await this.restart(permissionCommand(this.options.command, turbo));
          this.checkCancellation();
          this.turbo = turbo;
          await this.initialize();
        } catch (error) {
          this.turbo = previousTurbo;
          throw error;
        }
      });
    }
    this.checkCancellation();
    if (mode) {
      await this.withCancelAbort(() => this.select("mode", mode));
    }
    this.checkCancellation();
  }
  override close(): void {
    this.closeController.abort();
    super.close();
  }
  protected override readConfig(value: Json | undefined): void {
    super.readConfig(value);
    this.currentModel = this.setting("model")?.currentValue ?? "";
    this.currentEffort = this.setting("thought_level")?.currentValue ?? "";
  }
  protected override toolContent(value: Json | undefined): ObjectValue[] {
    return projectAntigravityToolContent(super.toolContent(value));
  }
  protected override permissionTool(tool: ObjectValue): ObjectValue {
    const input = optionalObject(tool.rawInput);
    return tool.kind === "execute" && typeof input.CommandLine === "string"
      ? { ...tool, rawInput: { ...input, command: input.CommandLine } }
      : tool;
  }
  override async steer(blocks: NativeBlock[]): Promise<boolean> {
    return this.steerPrompt(promptForAntigravity(blocks));
  }
  private async verifyTurnNotFailedUpstream(
    baseline: AntigravityTranscriptBaseline,
  ): Promise<void> {
    const assistantText = this.lastAssistantText();
    let inspection = inspectAntigravityTurnTranscript(
      this.session,
      baseline,
      process.env,
      assistantText,
    );
    if (inspection.status === "upstream_error") {
      throw new AntigravityUpstreamError(inspection.errorMessage ?? SAFE_UPSTREAM_GENERIC_ERROR);
    }
    if (inspection.status === "cancelled" || inspection.settled) return;
    if (candidateAntigravityAppDataDirs().length === 0) return;
    for (let attempt = 0; attempt < TRANSCRIPT_SETTLE_POLLS; attempt++) {
      if (this.isCancelled() || this.closeController.signal.aborted) return;
      await sleep(TRANSCRIPT_SETTLE_STEP_MS);
      if (this.isCancelled() || this.closeController.signal.aborted) return;
      inspection = inspectAntigravityTurnTranscript(
        this.session,
        baseline,
        process.env,
        assistantText,
      );
      if (inspection.status === "upstream_error") {
        throw new AntigravityUpstreamError(inspection.errorMessage ?? SAFE_UPSTREAM_GENERIC_ERROR);
      }
      if (inspection.status === "cancelled" || inspection.settled) return;
    }
  }
  async run(blocks: NativeBlock[], model: string, effort: string): Promise<undefined> {
    this.checkCancellation();
    this.verifySessionCwdIdentity();
    await this.select("model", model);
    check(this.currentModel === model, "Antigravity model selection did not apply");
    if (effort) {
      check(
        this.setting("thought_level")?.options.some((option) => option.value === effort),
        "Antigravity thinking level unavailable",
      );
      await this.select("thought_level", effort);
    }
    this.checkCancellation();
    const transcriptBaseline = captureAntigravityTranscriptBaseline(this.session);
    try {
      await this.prompt(promptForAntigravity(blocks));
      if (!this.isCancelled()) {
        await this.verifyTurnNotFailedUpstream(transcriptBaseline);
      }
    } finally {
      // Only release an archived owner after ACP can find its native context.
      // Ignore turn cancellation here so a cleanly interrupted turn still verifies persistence,
      // and never clobber saved state after permanent adapter close().
      if (!this.closeController.signal.aborted) {
        this.persist(await this.listed(this.session, false).catch(() => false));
      }
    }
    return undefined;
  }
}
