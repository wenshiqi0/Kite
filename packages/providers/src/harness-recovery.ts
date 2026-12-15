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
} from "node:fs";
import { basename, join } from "node:path";
import { processes } from "@kite/platform";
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

export const INTERRUPTED_ERROR_DEFAULT =
  "The previous harness turn was interrupted unexpectedly; inspect history before continuing";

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

function errorObject(value: unknown): ObjectValue | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const candidate = object(value);
  return typeof candidate.message === "string" && candidate.message.length > 0
    ? candidate
    : undefined;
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

  const defaultMessage = interruptionMessage(wasBlocked, queue.count);
  let finalStatus: "idle" | "done" | "failed" | "cancelled";
  let finalTurnId: string | undefined;
  let finalLastTurnStatus: "completed" | "failed" | "interrupted" | undefined;
  let finalError: ObjectValue | undefined;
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
      finalError = { message: defaultMessage };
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
    finalError = { message: defaultMessage };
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
  } else if (wasActive) {
    finalTurnId = oldTurnId || undefined;
    finalStatus = "cancelled";
    finalLastTurnStatus = finalTurnId ? "interrupted" : undefined;
    finalError = { message: defaultMessage };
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
  };
}
