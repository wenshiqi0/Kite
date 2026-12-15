import {
  appendFileSync,
  closeSync,
  constants,
  existsSync,
  fstatSync,
  fsyncSync,
  ftruncateSync,
  openSync,
  readSync,
  type StatsFs,
  statfsSync,
} from "node:fs";
import { basename, join } from "node:path";
import {
  diagnoseScopeOom,
  processes,
  SCOPE_UNIT_RE,
  type ScopeOomBaseline,
  type ScopeOomDiagnosis,
  type ScopeOomDiagnosisInput,
  scopeName,
} from "@kite/platform";
import {
  check,
  type ObjectValue,
  object,
  optionalString,
  parse,
  RPC_LIMIT,
  string,
} from "@kite/protocol";
import { atomic, live, processArgv, readJson } from "@kite/runtime";
import { listening, optionalObject } from "@kite/runtime/socket";
import { invalidateQuestionCache } from "./history";
import { checkpointMessage } from "./managed-history";
import { contentFingerprint } from "./media";

const SCAN_CHUNK = 64 * 1024;
const MAX_LINE_BYTES = Math.max(RPC_LIMIT, 4 * 1024 * 1024);
const LOW_DISK_TRUNCATED_BYTES = 64 * 1024 * 1024;
const CRITICAL_DISK_BYTES = 16 * 1024 * 1024;

export const INTERRUPTED_ERROR_DEFAULT =
  "The previous harness turn was interrupted unexpectedly; inspect history before continuing";
export const RECOVERY_CONTEXT_OPEN = "<kite-recovery-context>";
export const RECOVERY_CONTEXT_CLOSE = "</kite-recovery-context>";

export type RecoveryCause = "oom_killed" | "disk_full" | "interrupted" | "child_oom";

export interface RecoveryContext {
  cause: RecoveryCause;
  source?: "scope_journal" | "slice_counter";
  memory_limit_bytes?: number;
  memory_peak_bytes?: number;
  oom_events?: number;
  available_bytes?: number;
  was_blocked?: boolean;
  discarded_queued?: number;
}

export interface RecoveryDeps {
  diagnoseOom?: (input: ScopeOomDiagnosisInput) => Promise<ScopeOomDiagnosis>;
  statfs?: (path: string) => Pick<StatsFs, "blocks" | "bsize" | "bavail">;
}

export interface StateFileResult {
  exists: boolean;
  valid: boolean;
  value?: ObjectValue;
}

export interface HistoryBoundary {
  type: "task_started" | "task_complete" | "task_aborted";
  turnId: string;
  failed: boolean;
  error?: ObjectValue;
}

export interface HistoryTailInspection {
  exists: boolean;
  size: number;
  validEnd: number;
  truncated: boolean;
  trailingStream?: ObjectValue;
  lastBoundary?: HistoryBoundary;
}

export interface RecoveryResult {
  recovered: boolean;
  truncatedBytes: number;
  materializedStream: boolean;
  closedTurnId?: string;
  discardedQueued: number;
  status?: "idle" | "done" | "failed" | "cancelled";
  cause?: "oom_killed" | "disk_full" | "interrupted";
}

interface RawLine {
  start: number;
  end: number;
  hasNewline: boolean;
  oversized: boolean;
  bytes: Buffer;
}

function* reverseRawLines(fd: number, size: number): Generator<RawLine> {
  let pos = size;
  let lineEnd = size;
  let carryParts: Buffer[] = [];
  let carryBytes = 0;

  while (pos > 0) {
    const start = Math.max(0, pos - SCAN_CHUNK);
    const len = pos - start;
    const buf = Buffer.allocUnsafe(len);
    let filled = 0;
    while (filled < len) {
      const n = readSync(fd, buf, filled, len - filled, start + filled);
      if (n <= 0) break;
      filled += n;
    }
    const block = buf.subarray(0, filled);
    let idx = block.length;
    while (idx > 0) {
      const nl = block.lastIndexOf(10, idx - 1);
      if (nl < 0) break;
      const lineStart = start + nl + 1;
      if (lineStart < lineEnd) {
        const head = block.subarray(nl + 1, idx);
        const total = head.length + carryBytes;
        const oversized = total > MAX_LINE_BYTES;
        const raw = oversized
          ? Buffer.alloc(0)
          : carryParts.length
            ? Buffer.concat([head, ...carryParts], total)
            : head;
        const hasNewline = oversized
          ? carryParts.length > 0 && (carryParts.at(-1)?.at(-1) ?? 0) === 10
          : raw.length > 0 && raw[raw.length - 1] === 10;
        yield {
          start: lineStart,
          end: lineEnd,
          hasNewline,
          oversized,
          bytes: !oversized && hasNewline ? raw.subarray(0, raw.length - 1) : raw,
        };
        carryParts = [];
        carryBytes = 0;
      }
      lineEnd = lineStart;
      carryParts = [block.subarray(nl, nl + 1)];
      carryBytes = 1;
      idx = nl;
    }
    if (idx > 0) {
      const prefix = block.subarray(0, idx);
      if (carryBytes + prefix.length <= MAX_LINE_BYTES) {
        carryParts.unshift(prefix);
      } else {
        // Keep only the trailing newline marker if present so hasNewline stays accurate.
        const last = carryParts.at(-1);
        carryParts = last && last[last.length - 1] === 10 ? [Buffer.from([10])] : [];
      }
      carryBytes += prefix.length;
    }
    pos = start;
  }

  if (lineEnd > 0) {
    const oversized = carryBytes > MAX_LINE_BYTES;
    const raw = oversized ? Buffer.alloc(0) : Buffer.concat(carryParts, carryBytes);
    const hasNewline = oversized
      ? carryParts.length > 0 && (carryParts.at(-1)?.at(-1) ?? 0) === 10
      : raw.length > 0 && raw[raw.length - 1] === 10;
    yield {
      start: 0,
      end: lineEnd,
      hasNewline,
      oversized,
      bytes: !oversized && hasNewline ? raw.subarray(0, raw.length - 1) : raw,
    };
  }
}

export function readStateFile(path: string): StateFileResult {
  const file = join(path, "state.json");
  if (!existsSync(file)) return { exists: false, valid: true };
  try {
    return { exists: true, valid: true, value: object(readJson(file)) };
  } catch {
    return { exists: true, valid: false };
  }
}

export function hasLiveHarnessProcess(thread: string): boolean {
  const uid = process.getuid?.();
  for (const proc of processes().values()) {
    if (uid !== undefined && proc.uid !== uid) continue;
    let argv: string[];
    try {
      argv = processArgv(proc.pid);
    } catch {
      continue;
    }
    if (
      argv.includes(thread) &&
      (argv.includes("harness-owner") ||
        argv.some((arg) => basename(arg).startsWith("kite_harness_runtime.")))
    ) {
      return true;
    }
  }
  return false;
}

export async function socketListening(socketPath: string): Promise<boolean> {
  return existsSync(socketPath) && (await listening(socketPath));
}

export function isRecordedOwnerLive(state: ObjectValue, thread: string): boolean {
  if (
    typeof state.pid === "number" &&
    Number.isSafeInteger(state.pid) &&
    state.pid > 1 &&
    typeof state.start_ticks === "string" &&
    state.start_ticks.length > 0
  ) {
    return live(state.pid, state.start_ticks);
  }
  return hasLiveHarnessProcess(thread);
}

export function inspectHistoryTail(historyPath: string): HistoryTailInspection {
  if (!existsSync(historyPath)) {
    return { exists: false, size: 0, validEnd: 0, truncated: false };
  }
  const fd = openSync(historyPath, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const stat = fstatSync(fd);
    check(stat.isFile(), "invalid harness history file");
    const size = stat.size;
    if (size === 0) {
      return { exists: true, size: 0, validEnd: 0, truncated: false };
    }
    let validEnd = size;
    let foundValid = false;
    let collectingStream = true;
    let streamId: string | undefined;
    const streamPartsReversed: ObjectValue[] = [];
    let lastBoundary: HistoryBoundary | undefined;

    for (const raw of reverseRawLines(fd, size)) {
      let row: ObjectValue | undefined;
      if (!foundValid) {
        if (!raw.hasNewline) {
          validEnd = raw.start;
          continue;
        }
        if (raw.oversized) {
          foundValid = true;
          collectingStream = false;
          continue;
        }
        const text = raw.bytes.toString("utf8");
        try {
          row = object(parse(text));
        } catch {
          validEnd = raw.start;
          continue;
        }
        foundValid = true;
      } else {
        if (raw.oversized) {
          collectingStream = false;
          continue;
        }
        try {
          row = object(parse(raw.bytes.toString("utf8")));
        } catch {
          collectingStream = false;
          continue;
        }
      }

      if (collectingStream) {
        if (row.type === "kite_stream" && typeof row.id === "string" && row.id) {
          if (streamId === undefined) streamId = row.id;
          if (row.id === streamId) {
            streamPartsReversed.push(row);
            if (Array.isArray(optionalObject(row.payload).prefix)) {
              collectingStream = false;
            }
          } else {
            collectingStream = false;
          }
        } else {
          collectingStream = false;
        }
      }

      if (row.type === "event_msg") {
        const payload = optionalObject(row.payload);
        const type = optionalString(payload.type);
        if (type === "task_started" || type === "task_complete" || type === "task_aborted") {
          const turnId = optionalString(payload.turn_id);
          if (turnId) {
            const error =
              payload.error && typeof payload.error === "object" && !Array.isArray(payload.error)
                ? object(payload.error)
                : undefined;
            lastBoundary = {
              type,
              turnId,
              failed: payload.failed === true || payload.error != null,
              ...(error ? { error } : {}),
            };
            break;
          }
        }
      }
    }

    if (!foundValid) validEnd = 0;
    const trailingStream =
      streamPartsReversed.length > 0
        ? checkpointMessage(streamPartsReversed.toReversed())
        : undefined;
    return {
      exists: true,
      size,
      validEnd,
      truncated: validEnd < size,
      ...(trailingStream ? { trailingStream } : {}),
      ...(lastBoundary ? { lastBoundary } : {}),
    };
  } finally {
    closeSync(fd);
  }
}

function inspectQueue(path: string): { exists: boolean; dirty: boolean; count: number } {
  const file = join(path, "queued.json");
  if (!existsSync(file)) return { exists: false, dirty: false, count: 0 };
  try {
    const parsed = readJson(file, 36 * 1024 * 1024);
    if (Array.isArray(parsed)) {
      return { exists: true, dirty: parsed.length > 0, count: parsed.length };
    }
    return { exists: true, dirty: true, count: 0 };
  } catch {
    return { exists: true, dirty: true, count: 0 };
  }
}

export function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return "0 B";
  const gib = 1024 ** 3;
  const mib = 1024 ** 2;
  const kib = 1024;
  if (bytes >= gib) return `${(bytes / gib).toFixed(1)} GiB`;
  if (bytes >= mib) return `${(bytes / mib).toFixed(1)} MiB`;
  if (bytes >= kib) return `${(bytes / kib).toFixed(1)} KiB`;
  return `${Math.floor(bytes)} B`;
}

function nonNegativeInt(value: unknown): number | undefined {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : undefined;
}

function positiveInt(value: unknown): number | undefined {
  return typeof value === "number" && Number.isSafeInteger(value) && value > 0 ? value : undefined;
}

export function sanitizeTurnBaseline(value: unknown): ScopeOomBaseline | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = object(value);
  const budgetUnit = optionalString(raw.budget_unit);
  if (!budgetUnit || !SCOPE_UNIT_RE.test(budgetUnit)) return undefined;
  const sampledAt = positiveInt(raw.sampled_at_ms);
  if (sampledAt === undefined) return undefined;
  return {
    budget_unit: budgetUnit,
    slice_oom_kills: nonNegativeInt(raw.slice_oom_kills) ?? null,
    scope_oom_kills: nonNegativeInt(raw.scope_oom_kills) ?? null,
    memory_limit_bytes: positiveInt(raw.memory_limit_bytes) ?? null,
    sampled_at_ms: sampledAt,
  };
}

export function sanitizeRecoveryContext(value: unknown): RecoveryContext | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = object(value);
  const cause = optionalString(raw.cause);
  if (
    cause !== "oom_killed" &&
    cause !== "disk_full" &&
    cause !== "interrupted" &&
    cause !== "child_oom"
  ) {
    return undefined;
  }
  const source = optionalString(raw.source);
  const memoryLimit = positiveInt(raw.memory_limit_bytes);
  const memoryPeak = positiveInt(raw.memory_peak_bytes);
  const oomEvents = positiveInt(raw.oom_events);
  const availableBytes = nonNegativeInt(raw.available_bytes);
  const discardedQueued = positiveInt(raw.discarded_queued);
  return {
    cause,
    ...(source === "scope_journal" || source === "slice_counter" ? { source } : {}),
    ...(memoryLimit !== undefined ? { memory_limit_bytes: memoryLimit } : {}),
    ...(memoryPeak !== undefined ? { memory_peak_bytes: memoryPeak } : {}),
    ...(oomEvents !== undefined ? { oom_events: oomEvents } : {}),
    ...(availableBytes !== undefined ? { available_bytes: availableBytes } : {}),
    ...(raw.was_blocked === true ? { was_blocked: true } : {}),
    ...(discardedQueued !== undefined ? { discarded_queued: discardedQueued } : {}),
  };
}

export function formatChildOomNotice(oomKills: number, memoryLimitBytes?: number | null): string {
  const count = Math.max(1, Math.floor(oomKills));
  const limitSuffix =
    memoryLimitBytes && memoryLimitBytes > 0
      ? ` (memory limit: ${formatBytes(memoryLimitBytes)})`
      : "";
  return `Linux cgroup OOM killer terminated ${count} child process(es) during this turn${limitSuffix}; the session survived under OOMPolicy=continue. Reduce concurrency or memory usage before retrying heavy commands.`;
}

export function formatFailedChildOomError(
  oomKills: number,
  memoryLimitBytes?: number | null,
): string {
  const count = Math.max(1, Math.floor(oomKills));
  const limitSuffix =
    memoryLimitBytes && memoryLimitBytes > 0
      ? ` (memory limit: ${formatBytes(memoryLimitBytes)})`
      : "";
  return `Harness turn failed after ${count} child process(es) were terminated by the Linux cgroup OOM killer${limitSuffix}; inspect history and reduce concurrency or memory usage before retrying`;
}

export function formatRecoveryContextBlock(ctx: RecoveryContext): string {
  const lines: string[] = [RECOVERY_CONTEXT_OPEN];
  const extras: string[] = [];
  if (ctx.was_blocked) {
    extras.push("The turn was paused pending a user permission decision.");
  }
  if (ctx.discarded_queued && ctx.discarded_queued > 0) {
    extras.push(`${ctx.discarded_queued} queued follow-up message(s) were discarded and not sent.`);
  }
  if (ctx.cause === "oom_killed") {
    const metrics: string[] = [];
    if (ctx.memory_limit_bytes)
      metrics.push(`memory limit: ${formatBytes(ctx.memory_limit_bytes)}`);
    if (ctx.memory_peak_bytes) metrics.push(`peak: ${formatBytes(ctx.memory_peak_bytes)}`);
    if (ctx.source === "slice_counter" && ctx.oom_events) {
      metrics.push(`slice OOM kills +${ctx.oom_events}`);
    }
    const detail = metrics.length ? ` (${metrics.join(", ")})` : "";
    lines.push(
      ctx.source === "slice_counter"
        ? `Notice: The previous turn likely ended because the Linux cgroup OOM killer terminated the harness process${detail}.`
        : `Notice: The previous turn ended because the Linux cgroup OOM killer terminated the harness process${detail}.`,
    );
    lines.push(...extras);
    lines.push(
      "Do not blindly re-run the same high-memory or high-concurrency command. Inspect partial workspace/git state first, then reduce parallelism or memory usage (for example fewer test/linter workers, smaller --max-old-space-size, or sequential steps) before retrying.",
    );
  } else if (ctx.cause === "disk_full") {
    const freeDetail =
      ctx.available_bytes !== undefined
        ? ` (${formatBytes(ctx.available_bytes)} free on harness storage)`
        : "";
    lines.push(
      `Notice: The previous turn was interrupted because disk space was exhausted${freeDetail}.`,
    );
    lines.push(...extras);
    lines.push(
      "Inspect disk usage (df -h) and partial workspace state first, and clear temporary files or caches before running heavy write operations.",
    );
  } else if (ctx.cause === "child_oom") {
    const count = ctx.oom_events && ctx.oom_events > 0 ? ctx.oom_events : 1;
    const limitSuffix = ctx.memory_limit_bytes
      ? ` (memory limit: ${formatBytes(ctx.memory_limit_bytes)})`
      : "";
    lines.push(
      `Notice: During the previous turn, ${count} child process(es) inside this session's cgroup scope were terminated by the Linux OOM killer${limitSuffix}, while the session remained active under OOMPolicy=continue.`,
    );
    lines.push(
      "Do not blindly repeat the same high-memory or high-concurrency workload. Lower worker parallelism or memory limits and run heavy steps sequentially if retrying.",
    );
  } else {
    lines.push("Notice: The previous turn ended unexpectedly before completion.");
    lines.push(...extras);
    lines.push(
      "Inspect partial workspace/git state before continuing instead of assuming prior commands finished.",
    );
  }
  lines.push(RECOVERY_CONTEXT_CLOSE);
  return lines.join("\n");
}

function availableDiskBytes(
  path: string,
  readStatfs: (target: string) => Pick<StatsFs, "blocks" | "bsize" | "bavail"> = statfsSync,
): number | null {
  try {
    const stats = readStatfs(path);
    const { blocks, bsize, bavail } = stats;
    if (
      ![blocks, bsize, bavail].every(Number.isSafeInteger) ||
      blocks <= 0 ||
      bsize <= 0 ||
      bavail < 0 ||
      bavail > blocks
    ) {
      return null;
    }
    const available = bavail * bsize;
    return Number.isSafeInteger(available) && available >= 0 ? available : null;
  } catch {
    return null;
  }
}

function interruptionMessage(wasBlocked: boolean, discardedQueueCount: number): string {
  const queueSuffix =
    discardedQueueCount > 0 ? ` and ${discardedQueueCount} queued message(s) were not sent` : "";
  if (wasBlocked) {
    return `The previous harness turn was interrupted unexpectedly while awaiting approval${queueSuffix}; inspect history before continuing`;
  }
  if (discardedQueueCount > 0) {
    return `The previous harness turn was interrupted unexpectedly${queueSuffix}; inspect history before continuing`;
  }
  return INTERRUPTED_ERROR_DEFAULT;
}

function deriveBudgetUnit(
  old: ObjectValue | undefined,
  baseline?: ScopeOomBaseline,
): string | undefined {
  if (baseline?.budget_unit) return baseline.budget_unit;
  if (
    old &&
    typeof old.pid === "number" &&
    Number.isSafeInteger(old.pid) &&
    old.pid > 1 &&
    typeof old.start_ticks === "string" &&
    /^\d+$/.test(old.start_ticks)
  ) {
    try {
      return scopeName("kite-harness", old.pid, old.start_ticks);
    } catch {
      return undefined;
    }
  }
  return undefined;
}

interface DiagnosedCrash {
  cause: "oom_killed" | "disk_full" | "interrupted";
  error: ObjectValue;
  context: RecoveryContext;
}

async function diagnoseCrashCause(
  path: string,
  old: ObjectValue | undefined,
  wasBlocked: boolean,
  discardedQueueCount: number,
  hadTruncatedTail: boolean,
  deps?: RecoveryDeps,
): Promise<DiagnosedCrash> {
  const blockedSuffix = wasBlocked ? " while awaiting approval" : "";
  const queueSuffix =
    discardedQueueCount > 0 ? ` and ${discardedQueueCount} queued message(s) were not sent` : "";
  const baseContext: Omit<RecoveryContext, "cause"> = {
    ...(wasBlocked ? { was_blocked: true } : {}),
    ...(discardedQueueCount > 0 ? { discarded_queued: discardedQueueCount } : {}),
  };

  // 1. Check Linux cgroup / journald OOM diagnosis first.
  const baseline = sanitizeTurnBaseline(old?.turn_baseline);
  const budgetUnit = deriveBudgetUnit(old, baseline);
  if (budgetUnit) {
    try {
      const probe = deps?.diagnoseOom ?? diagnoseScopeOom;
      const oom = await probe({
        budget_unit: budgetUnit,
        slice_oom_kills: baseline?.slice_oom_kills ?? null,
        scope_oom_kills: baseline?.scope_oom_kills ?? null,
        memory_limit_bytes: baseline?.memory_limit_bytes ?? null,
        started_at_ms: baseline?.sampled_at_ms ?? null,
      });
      if (oom.oom_detected) {
        const metrics: string[] = [];
        if (oom.memory_limit_bytes && oom.memory_limit_bytes > 0) {
          metrics.push(`memory limit: ${formatBytes(oom.memory_limit_bytes)}`);
        }
        if (oom.memory_peak_bytes && oom.memory_peak_bytes > 0) {
          metrics.push(`peak: ${formatBytes(oom.memory_peak_bytes)}`);
        }
        if (oom.source === "slice_counter" && oom.oom_events > 0) {
          metrics.push(`slice OOM kills +${oom.oom_events}`);
        }
        const detail = metrics.length ? ` (${metrics.join(", ")})` : "";
        const lead =
          oom.source === "slice_counter"
            ? `The previous harness turn was likely terminated by the Linux cgroup OOM killer${detail}`
            : `The previous harness turn was terminated by the Linux cgroup OOM killer${detail}`;
        return {
          cause: "oom_killed",
          error: {
            code: "oom_killed",
            message: `${lead}${blockedSuffix}${queueSuffix}; inspect history and reduce concurrency or memory usage before retrying`,
          },
          context: {
            cause: "oom_killed",
            ...(oom.source === "scope_journal" || oom.source === "slice_counter"
              ? { source: oom.source }
              : {}),
            ...(oom.memory_limit_bytes && oom.memory_limit_bytes > 0
              ? { memory_limit_bytes: oom.memory_limit_bytes }
              : {}),
            ...(oom.memory_peak_bytes && oom.memory_peak_bytes > 0
              ? { memory_peak_bytes: oom.memory_peak_bytes }
              : {}),
            ...(oom.oom_events > 0 ? { oom_events: oom.oom_events } : {}),
            ...baseContext,
          },
        };
      }
    } catch {
      /* OOM diagnosis is strictly best-effort; fall through to disk/generic */
    }
  }

  // 2. Check filesystem exhaustion (ENOSPC) on harness state storage.
  const available = availableDiskBytes(path, deps?.statfs);
  if (
    available !== null &&
    (available === 0 ||
      available <= CRITICAL_DISK_BYTES ||
      (hadTruncatedTail && available <= LOW_DISK_TRUNCATED_BYTES))
  ) {
    return {
      cause: "disk_full",
      error: {
        code: "disk_full",
        message: `The previous harness turn was interrupted because disk space was exhausted (${formatBytes(available)} free)${blockedSuffix}${queueSuffix}; free disk space and inspect history before retrying`,
      },
      context: {
        cause: "disk_full",
        available_bytes: available,
        ...baseContext,
      },
    };
  }

  // 3. Fallback: generic abnormal interruption (preserves exact wording without code prefix).
  return {
    cause: "interrupted",
    error: { message: interruptionMessage(wasBlocked, discardedQueueCount) },
    context: {
      cause: "interrupted",
      ...baseContext,
    },
  };
}

function appendHistoryRow(historyPath: string, row: ObjectValue): void {
  const line = `${JSON.stringify(row)}\n`;
  check(Buffer.byteLength(line) <= RPC_LIMIT, "harness event exceeds transport limit");
  const fd = openSync(historyPath, "a", 0o600);
  try {
    const size = fstatSync(fd).size;
    try {
      appendFileSync(fd, line);
      fsyncSync(fd);
    } catch (error) {
      try {
        ftruncateSync(fd, size);
      } catch {
        /* preserve the original write failure */
      }
      throw error;
    }
  } finally {
    closeSync(fd);
  }
}

function sanitizeSettings(value: unknown): Record<string, string> | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const out: Record<string, string> = {};
  for (const [key, entry] of Object.entries(value)) {
    if (typeof entry === "string") out[key] = entry;
  }
  return Object.keys(out).length ? out : undefined;
}

export function sanitizeErrorObject(value: unknown, maxLength = 2048): ObjectValue | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const candidate = object(value);
  if (typeof candidate.message !== "string" || candidate.message.length === 0) return undefined;
  const message = candidate.message.slice(0, maxLength);
  const code = optionalString(candidate.code);
  return {
    ...(code && code.length <= 64 ? { code } : {}),
    message,
  };
}

function errorObject(value: unknown): ObjectValue | undefined {
  return sanitizeErrorObject(value);
}

/**
 * Atomically and idempotently close out a dead managed harness whose previous owner
 * exited abnormally (e.g. cgroup OOM, SIGKILL, ENOSPC, or corrupt state.json).
 *
 * Caller MUST hold `owner.lock` and MUST have already verified that `owner.sock` is
 * not listening and no live owner process exists for this thread.
 */
export async function recoverInterruptedHarness(
  path: string,
  stateFile: StateFileResult = readStateFile(path),
  deps?: RecoveryDeps,
): Promise<RecoveryResult> {
  const historyPath = join(path, "history.jsonl");
  const old = stateFile.valid ? stateFile.value : undefined;
  const oldStatus = old ? optionalString(old.status) : "";
  const oldTurnId = old ? optionalString(old.turn_id) : "";
  const wasActive = oldStatus === "working" || oldStatus === "blocked";
  const wasBlocked = oldStatus === "blocked";
  const stateCorrupt = stateFile.exists && !stateFile.valid;

  const queue = inspectQueue(path);
  const tail = inspectHistoryTail(historyPath);

  const hasUnclosedTurn = tail.lastBoundary?.type === "task_started";
  const needsStateRepair =
    wasActive || stateCorrupt || (!stateFile.exists && (tail.exists || queue.exists));
  const needsRecovery = needsStateRepair || tail.truncated || hasUnclosedTurn || queue.dirty;

  if (!needsRecovery) {
    return {
      recovered: false,
      truncatedBytes: 0,
      materializedStream: false,
      discardedQueued: 0,
    };
  }

  let truncatedBytes = 0;
  if (tail.exists && tail.truncated) {
    const fd = openSync(historyPath, constants.O_RDWR | constants.O_NOFOLLOW, 0o600);
    try {
      const stat = fstatSync(fd);
      check(stat.isFile(), "invalid harness history file");
      if (tail.validEnd < stat.size) {
        truncatedBytes = stat.size - tail.validEnd;
        ftruncateSync(fd, tail.validEnd);
        fsyncSync(fd);
      }
    } finally {
      closeSync(fd);
    }
    if (truncatedBytes > 0) {
      await invalidateQuestionCache(historyPath);
    }
  }

  let materializedStream = false;
  if (tail.trailingStream) {
    const payload = object(tail.trailingStream.payload);
    appendHistoryRow(historyPath, {
      id: string(tail.trailingStream.id),
      type: "response_item",
      payload: {
        ...payload,
        _kite_content_fingerprint: contentFingerprint(payload.content),
      },
    });
    materializedStream = true;
  }

  const preservedRecoveryContext = sanitizeRecoveryContext(old?.recovery_context);
  let finalStatus: "idle" | "done" | "failed" | "cancelled";
  let finalTurnId: string | undefined;
  let finalLastTurnStatus: "completed" | "failed" | "interrupted" | undefined;
  let finalError: ObjectValue | undefined;
  let finalRecoveryContext: RecoveryContext | undefined = preservedRecoveryContext;
  let diagnosedCause: "oom_killed" | "disk_full" | "interrupted" | undefined;
  let interruptedRecovery = false;
  let closedTurnId: string | undefined;

  if (tail.lastBoundary?.type === "task_started") {
    const turnId = tail.lastBoundary.turnId;
    closedTurnId = turnId;
    finalTurnId = turnId;
    if (oldStatus === "failed") {
      finalError = errorObject(old?.last_error) ?? {
        message: "The previous harness turn failed; inspect history before retrying",
      };
      appendHistoryRow(historyPath, {
        id: `${turnId}:task_complete`,
        type: "event_msg",
        payload: {
          type: "task_complete",
          turn_id: turnId,
          failed: true,
          error: finalError,
        },
      });
      finalStatus = "failed";
      finalLastTurnStatus = "failed";
    } else {
      const diagnosed = await diagnoseCrashCause(
        path,
        old,
        wasBlocked,
        queue.count,
        truncatedBytes > 0,
        deps,
      );
      diagnosedCause = diagnosed.cause;
      finalError = diagnosed.error;
      finalRecoveryContext = diagnosed.context;
      appendHistoryRow(historyPath, {
        id: `${turnId}:task_aborted`,
        type: "event_msg",
        payload: {
          type: "task_aborted",
          turn_id: turnId,
          failed: true,
          error: finalError,
        },
      });
      finalStatus = "cancelled";
      finalLastTurnStatus = "interrupted";
      interruptedRecovery = true;
    }
  } else if (wasActive && oldTurnId && tail.lastBoundary?.turnId !== oldTurnId) {
    // Active turn recorded in state.json never had its boundary persisted in history.jsonl
    // (or history was truncated/absent). Write an auditable task_aborted record idempotently.
    closedTurnId = oldTurnId;
    finalTurnId = oldTurnId;
    const diagnosed = await diagnoseCrashCause(
      path,
      old,
      wasBlocked,
      queue.count,
      truncatedBytes > 0,
      deps,
    );
    diagnosedCause = diagnosed.cause;
    finalError = diagnosed.error;
    finalRecoveryContext = diagnosed.context;
    appendHistoryRow(historyPath, {
      id: `${oldTurnId}:task_aborted`,
      type: "event_msg",
      payload: {
        type: "task_aborted",
        turn_id: oldTurnId,
        failed: true,
        error: finalError,
      },
    });
    finalStatus = "cancelled";
    finalLastTurnStatus = "interrupted";
    interruptedRecovery = true;
  } else if (tail.lastBoundary?.type === "task_complete") {
    finalTurnId = tail.lastBoundary.turnId;
    if (wasActive) {
      finalRecoveryContext = undefined;
    }
    if (tail.lastBoundary.failed) {
      finalStatus = "failed";
      finalLastTurnStatus = "failed";
      finalError = tail.lastBoundary.error ?? errorObject(old?.last_error);
    } else {
      finalStatus = "done";
      finalLastTurnStatus = "completed";
    }
  } else if (tail.lastBoundary?.type === "task_aborted") {
    finalTurnId = tail.lastBoundary.turnId;
    finalStatus = "cancelled";
    finalLastTurnStatus = "interrupted";
    finalError = tail.lastBoundary.error ?? errorObject(old?.last_error);
    interruptedRecovery =
      old?.interrupted_recovery === true || Boolean(tail.lastBoundary.error) || wasActive;
    if (!finalRecoveryContext && interruptedRecovery) {
      const code = optionalString(finalError?.code);
      const cause: "oom_killed" | "disk_full" | "interrupted" =
        code === "oom_killed" || code === "disk_full" ? code : "interrupted";
      finalRecoveryContext = {
        cause,
        ...(wasBlocked ? { was_blocked: true } : {}),
        ...(queue.count > 0 ? { discarded_queued: queue.count } : {}),
      };
    }
  } else if (wasActive) {
    finalTurnId = oldTurnId || undefined;
    finalStatus = "cancelled";
    finalLastTurnStatus = finalTurnId ? "interrupted" : undefined;
    const diagnosed = await diagnoseCrashCause(
      path,
      old,
      wasBlocked,
      queue.count,
      truncatedBytes > 0,
      deps,
    );
    diagnosedCause = diagnosed.cause;
    finalError = diagnosed.error;
    finalRecoveryContext = diagnosed.context;
    interruptedRecovery = true;
  } else if (
    oldStatus === "done" ||
    oldStatus === "failed" ||
    oldStatus === "cancelled" ||
    oldStatus === "idle"
  ) {
    finalStatus = oldStatus;
    finalTurnId = oldTurnId || undefined;
    const savedLast = optionalString(old?.last_turn_status);
    finalLastTurnStatus =
      oldStatus === "done"
        ? "completed"
        : oldStatus === "failed"
          ? "failed"
          : oldStatus === "cancelled"
            ? "interrupted"
            : savedLast === "completed" || savedLast === "failed" || savedLast === "interrupted"
              ? savedLast
              : undefined;
    finalError = errorObject(old?.last_error);
    interruptedRecovery = old?.interrupted_recovery === true;
  } else {
    // Corrupt/missing state.json with no history boundary: repair to clean idle without fabricating an error.
    finalStatus = "idle";
  }

  if (queue.dirty) {
    atomic(join(path, "queued.json"), []);
  }

  if (needsStateRepair || closedTurnId !== undefined) {
    const prevRevision =
      old &&
      typeof old.revision === "number" &&
      Number.isSafeInteger(old.revision) &&
      old.revision >= 0
        ? old.revision
        : 0;
    const preservedSettings = sanitizeSettings(old?.session_settings);
    atomic(join(path, "state.json"), {
      protocol: 2,
      status: finalStatus,
      revision: prevRevision + 1,
      pid: old && typeof old.pid === "number" && Number.isSafeInteger(old.pid) ? old.pid : 0,
      start_ticks: old && typeof old.start_ticks === "string" ? old.start_ticks : "",
      turn_id: finalTurnId ?? null,
      ...(finalLastTurnStatus ? { last_turn_status: finalLastTurnStatus } : {}),
      ...(finalError ? { last_error: finalError } : {}),
      ...(interruptedRecovery ? { interrupted_recovery: true } : {}),
      ...(finalRecoveryContext ? { recovery_context: finalRecoveryContext } : {}),
      ...(preservedSettings ? { session_settings: preservedSettings } : {}),
    });
  }

  return {
    recovered: true,
    truncatedBytes,
    materializedStream,
    ...(closedTurnId ? { closedTurnId } : {}),
    discardedQueued: queue.count,
    status: finalStatus,
    ...(diagnosedCause ? { cause: diagnosedCause } : {}),
  };
}
