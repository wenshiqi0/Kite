import {
  closeSync,
  constants,
  existsSync,
  fstatSync,
  openSync,
  readSync,
  realpathSync,
} from "node:fs";
import { dirname, join } from "node:path";
import {
  type Json,
  type ObjectValue,
  object,
  optionalString,
  parse,
  type SessionRecord,
} from "@kite/protocol";
import { home } from "@kite/runtime";
import { optionalObject } from "@kite/runtime/socket";
import { within } from "./acp-backend";
import {
  type ConversationTurn,
  type TurnResult,
  type TurnTimestampSource,
  tailText,
} from "./acp-state";
import { codexHistoryFiles, codexThread } from "./codex-storage";
import { harnessDirectory } from "./harness";
import { historyRows } from "./managed-history";

const HISTORY_LIMIT = 4 * 1024 * 1024;
const MAX_STREAM_SCAN_BYTES = 128 * 1024 * 1024;
const STREAM_CHUNK_BYTES = 256 * 1024;
const MAX_PREFIX_LINE_BYTES = 512 * 1024;
const MAX_BUFFERED_TEXT_BYTES = 256 * 1024;
const MAX_RETAINED_TURNS = 256;

export interface HistoryReadOptions {
  includeIncomplete?: boolean;
  incompleteStatus?: "in_progress" | "interrupted" | "failed";
}

export interface LatestHistoryTurn {
  turnId?: string;
  lastTurnStatus: "completed" | "failed" | "interrupted" | "in_progress";
  completed: boolean;
  hasPublicOutput?: boolean;
  updatedAt: string;
  timestampSource: TurnTimestampSource;
}

export interface LatestHistorySummary {
  latest: LatestHistoryTurn;
  lastCompleted?: LatestHistoryTurn;
}

const LATEST_SUMMARY_WINDOWS = [64 * 1024, 512 * 1024, HISTORY_LIMIT] as const;

function source(record: SessionRecord): string | undefined {
  const thread = codexThread(record);
  if (thread) {
    const paths = [false, true].flatMap((archived) => codexHistoryFiles(thread, archived));
    const path = paths.length === 1 ? paths[0] : undefined;
    if (!path) return;
    const root = process.env.CODEX_HOME || join(home(), ".codex");
    const allowed = ["sessions", "archived_sessions"].map((folder) => join(root, folder));
    if (allowed.some((base) => existsSync(base) && within(realpathSync(base), realpathSync(path))))
      return path;
  } else if (record.reference?.source === "kite:harness") {
    const path = join(harnessDirectory(record.reference.value), "history.jsonl");
    if (existsSync(path) && realpathSync(dirname(path)) === dirname(realpathSync(path)))
      return path;
  }
  return undefined;
}

function publicText(value: Json | undefined): string {
  if (typeof value === "string") return value;
  if (Array.isArray(value))
    return value
      .map((entry) =>
        typeof entry === "string" ? entry : optionalString(optionalObject(entry).text),
      )
      .filter(Boolean)
      .join("\n");
  return "";
}

function extractIsoTimestamp(entry: ObjectValue): string | undefined {
  const payload = optionalObject(entry.payload);
  for (const raw of [
    entry.timestamp,
    entry.created_at,
    entry.updated_at,
    payload.timestamp,
    payload.created_at,
  ]) {
    if (typeof raw === "string" && raw.trim()) {
      const ms = Date.parse(raw);
      if (Number.isFinite(ms) && ms > 0) return new Date(ms).toISOString();
    } else if (typeof raw === "number" && Number.isFinite(raw) && raw > 0) {
      const ms = raw > 1e12 ? raw : raw * 1000;
      if (ms <= 253_402_300_799_000) {
        const parsed = new Date(ms);
        if (Number.isFinite(parsed.getTime())) return parsed.toISOString();
      }
    }
  }
  return undefined;
}

function statusToStopReason(status: string): string {
  if (status === "in_progress") return "in_progress";
  if (status === "failed") return "failed";
  if (status === "interrupted") return "cancelled";
  return "end_turn";
}

function extractToolCommand(payload: ObjectValue): string {
  const name = optionalString(payload.name);
  const raw = optionalString(payload.arguments) || optionalString(payload.input);
  if (raw) {
    try {
      const args = optionalObject(parse(raw));
      return optionalString(args.command) || optionalString(args.cmd) || name;
    } catch {
      /* The original tool name is still available. */
    }
  }
  return name;
}

interface ParsedHistory {
  turns: ConversationTurn[];
  openTurn?: ConversationTurn;
  fallbackTurns: ConversationTurn[];
}

/** Fast pre-filter for prefix lines (>4 MiB before EOF) so giant tool dumps
 * and reasoning records are skipped without JSON decoding or full-file RAM. */
function isSkeletonCandidateLine(line: string): boolean {
  if (!line || line.length > MAX_PREFIX_LINE_BYTES) return false;
  if (
    line.includes('"task_started"') ||
    line.includes('"task_complete"') ||
    line.includes('"task_aborted"')
  ) {
    return true;
  }
  if (
    line.includes('"function_call_output"') ||
    line.includes('"custom_tool_call_output"') ||
    line.includes('"function_call"') ||
    line.includes('"custom_tool_call"') ||
    line.includes('"kite_stream"')
  ) {
    return false;
  }
  return line.includes('"message"');
}

const UUID_V7_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function uuidV7IsoTimestamp(turnId: string | undefined): string | undefined {
  if (!turnId || !UUID_V7_RE.test(turnId)) return undefined;
  const ms = Number.parseInt(turnId.replace(/-/g, "").slice(0, 12), 16);
  return Number.isFinite(ms) && ms > 0 ? new Date(ms).toISOString() : undefined;
}

function resolveTurnTimestamp(
  recordedTs: string | undefined,
  turnId: string | undefined,
  fallbackUpdatedAt: string,
): { updatedAt: string; timestampSource: TurnTimestampSource } {
  if (recordedTs) return { updatedAt: recordedTs, timestampSource: "recorded" };
  const fromId = uuidV7IsoTimestamp(turnId);
  if (fromId) return { updatedAt: fromId, timestampSource: "turn_id" };
  return { updatedAt: fallbackUpdatedAt, timestampSource: "file_mtime" };
}

function pushBoundedText(target: string[], chunk: string, separator = ""): boolean {
  if (!chunk) return false;
  target.push(chunk);
  const sepBytes = Buffer.byteLength(separator);
  let total = 0;
  for (let i = 0; i < target.length; i++) {
    if (i > 0) total += sepBytes;
    total += Buffer.byteLength(target[i] ?? "");
  }
  if (total > MAX_BUFFERED_TEXT_BYTES) {
    const kept = tailText(target.join(separator), MAX_BUFFERED_TEXT_BYTES);
    target.length = 0;
    target.push(kept);
    return true;
  }
  return false;
}

function parseHistory(
  record: SessionRecord,
  options?: HistoryReadOptions,
  requestedTurnId?: string,
): ParsedHistory {
  const path = source(record);
  if (!path) return { turns: [], fallbackTurns: [] };
  const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  let fileSize = 0;
  let mtime = 0;
  const managed = record.reference?.source === "kite:harness";

  // Turn accumulator shared seamlessly across streaming prefix + 4 MiB tail.
  let clipped = false;
  let prefixClipped = false;
  let sawSkeletonPrefix = false;
  let turnFromSkeletonPrefix = false;
  let turnBufferTruncated = false;
  let current: string | undefined;
  let turnUpdatedAt: string | undefined;
  let pendingUser: string[] = [];
  let pendingUserTruncated = false;
  let pendingUpdatedAt: string | undefined;
  let fallbackMessagesTruncated = false;
  const user: string[] = [];
  const reply: string[] = [];
  const managedReplyById = new Map<string, number>();
  const tools = new Map<string, ObjectValue>();
  const turns: ConversationTurn[] = [];
  let requestedTurn: ConversationTurn | undefined;
  const fallbackMessages: Array<{ role: "user" | "assistant"; text: string; updatedAt?: string }> =
    [];

  const recordCompletedTurn = (turn: ConversationTurn): void => {
    if (requestedTurnId && turn.turnId === requestedTurnId) {
      requestedTurn = turn;
    }
    turns.push(turn);
    if (turns.length > MAX_RETAINED_TURNS) {
      // Preserve turn 0 (initial user instructions) while evicting oldest middle turns.
      turns.splice(1, turns.length - MAX_RETAINED_TURNS);
    }
  };

  const resetTurnBuffers = (): void => {
    user.length = 0;
    reply.length = 0;
    managedReplyById.clear();
    tools.clear();
    turnUpdatedAt = undefined;
    turnFromSkeletonPrefix = false;
    turnBufferTruncated = false;
  };

  const boundedField = (value: string, maxBytes: number): string => {
    const retained = tailText(value, maxBytes);
    if (retained !== value) turnBufferTruncated = true;
    return retained;
  };

  const processRow = (
    entry: ObjectValue,
    includeTools: boolean,
    fallbackUpdatedAt: string,
  ): void => {
    const entryTs = extractIsoTimestamp(entry);
    const payload = optionalObject(entry.payload);
    if (!includeTools) turnFromSkeletonPrefix = true;
    if (entry.type === "event_msg") {
      const id = optionalString(payload.turn_id);
      if (!id) return;
      if (payload.type === "task_started") {
        if (current) {
          const prior = flushOpen("interrupted", fallbackUpdatedAt);
          if (prior && (prior.reply.trim() || prior.tools.length > 0 || prior.user)) {
            recordCompletedTurn(prior);
          }
        }
        current = id;
        clipped = false;
        resetTurnBuffers();
        if (!includeTools) turnFromSkeletonPrefix = true;
        if (pendingUser.length) {
          for (const part of pendingUser) {
            if (pushBoundedText(user, part, "\n")) turnBufferTruncated = true;
          }
          if (pendingUserTruncated) turnBufferTruncated = true;
          pendingUser = [];
          pendingUserTruncated = false;
        }
        turnUpdatedAt = entryTs ?? pendingUpdatedAt;
        pendingUpdatedAt = undefined;
      } else if (payload.type === "task_complete" || payload.type === "task_aborted") {
        const matching = current === id || clipped;
        const userText = matching ? user.join("\n").trim() : "";
        const replyText = matching ? reply.join("\n\n") : "";
        const toolList = matching ? [...tools.values()] : [];
        const { updatedAt: effectiveUpdatedAt, timestampSource } = resolveTurnTimestamp(
          entryTs ?? (matching ? turnUpdatedAt : undefined),
          id,
          fallbackUpdatedAt,
        );
        const wasExactMatch = current === id;
        const hadSkeletonPrefix = turnFromSkeletonPrefix;
        const hadBufferTruncated = turnBufferTruncated;
        clipped = false;
        current = undefined;
        pendingUser = [];
        pendingUserTruncated = false;
        pendingUpdatedAt = undefined;
        resetTurnBuffers();
        const final = optionalString(payload.last_agent_message);
        const combinedReply =
          replyText && final
            ? replyText.trimEnd().endsWith(final.trim())
              ? replyText
              : `${replyText}\n\n${final}`
            : replyText || final;
        const status =
          payload.type === "task_aborted"
            ? "interrupted"
            : payload.failed || payload.error
              ? "failed"
              : "completed";
        recordCompletedTurn({
          turnId: id,
          ...(userText ? { user: userText } : {}),
          reply: combinedReply,
          tools: toolList,
          stopReason: statusToStopReason(status),
          lastTurnStatus: status,
          completed: true,
          truncated: !wasExactMatch || prefixClipped || hadSkeletonPrefix || hadBufferTruncated,
          updatedAt: effectiveUpdatedAt,
          timestampSource,
        });
      }
      return;
    }
    if (entry.type !== "response_item") return;
    if (payload.type === "message") {
      if (payload.role === "user") {
        const text = publicText(payload.content).trim();
        if (text) {
          fallbackMessages.push({
            role: "user",
            text,
            ...(entryTs ? { updatedAt: entryTs } : {}),
          });
          if (fallbackMessages.length > MAX_RETAINED_TURNS * 2) {
            fallbackMessages.splice(1, fallbackMessages.length - MAX_RETAINED_TURNS * 2);
            fallbackMessagesTruncated = true;
          }
          if (current || clipped) {
            if (pushBoundedText(user, text, "\n")) {
              turnBufferTruncated = true;
            }
            if (entryTs) turnUpdatedAt = entryTs;
          } else {
            if (pushBoundedText(pendingUser, text, "\n")) {
              pendingUserTruncated = true;
            }
            if (entryTs) pendingUpdatedAt = entryTs;
          }
        }
        return;
      }
      if (
        payload.role === "assistant" &&
        payload.channel !== "analysis" &&
        payload.phase !== "analysis"
      ) {
        const text = publicText(payload.content);
        if (text) {
          fallbackMessages.push({
            role: "assistant",
            text,
            ...(entryTs ? { updatedAt: entryTs } : {}),
          });
          if (fallbackMessages.length > MAX_RETAINED_TURNS * 2) {
            fallbackMessages.splice(1, fallbackMessages.length - MAX_RETAINED_TURNS * 2);
            fallbackMessagesTruncated = true;
          }
          if (current || clipped) {
            const msgId = managed && typeof entry.id === "string" && entry.id ? entry.id : "";
            if (msgId) {
              const existingIdx = managedReplyById.get(msgId);
              if (existingIdx !== undefined) {
                reply[existingIdx] = text;
              } else {
                managedReplyById.set(msgId, reply.length);
                reply.push(text);
              }
            } else if (pushBoundedText(reply, text)) {
              turnBufferTruncated = true;
            }
            if (entryTs) turnUpdatedAt = entryTs;
          }
        }
        return;
      }
    }
    if (!includeTools || (!clipped && !current)) return;
    if (
      (payload.type === "function_call" || payload.type === "custom_tool_call") &&
      typeof payload.call_id === "string"
    ) {
      const name = extractToolCommand(payload);
      if (tools.size >= 24) {
        const oldest = tools.keys().next().value;
        if (oldest) tools.delete(oldest);
        turnBufferTruncated = true;
      }
      tools.set(payload.call_id, {
        id: boundedField(payload.call_id, 128),
        type: "tool",
        command: boundedField(name, 2048),
        status: "in_progress",
      });
      if (entryTs) turnUpdatedAt = entryTs;
    } else if (
      (payload.type === "function_call_output" || payload.type === "custom_tool_call_output") &&
      typeof payload.call_id === "string"
    ) {
      const tool = tools.get(payload.call_id);
      if (!tool) return;
      tool.status =
        payload.failed === true || (typeof payload.exitCode === "number" && payload.exitCode !== 0)
          ? "failed"
          : "completed";
      tool.output = boundedField(publicText(payload.output), 32 * 1024);
      if (typeof payload.exitCode === "number") tool.exitCode = payload.exitCode;
      if (entryTs) turnUpdatedAt = entryTs;
    }
  };

  const flushOpen = (
    status: "in_progress" | "interrupted" | "failed",
    fallbackUpdatedAt: string,
  ): ConversationTurn | undefined => {
    if (!current) return undefined;
    const userText = user.join("\n").trim();
    const replyText = reply.join("\n\n");
    const toolList = [...tools.values()];
    const { updatedAt: effectiveUpdatedAt, timestampSource } = resolveTurnTimestamp(
      turnUpdatedAt,
      current,
      fallbackUpdatedAt,
    );
    return {
      turnId: current,
      ...(userText ? { user: userText } : {}),
      reply: replyText,
      tools: toolList,
      stopReason: statusToStopReason(status),
      lastTurnStatus: status,
      completed: false,
      truncated: prefixClipped || turnFromSkeletonPrefix || turnBufferTruncated,
      updatedAt: effectiveUpdatedAt,
      timestampSource,
    };
  };

  let updatedAt = "";
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile()) return { turns: [], fallbackTurns: [] };
    fileSize = stat.size;
    mtime = stat.mtimeMs;
    updatedAt = new Date(mtime).toISOString();

    if (fileSize <= HISTORY_LIMIT) {
      const bytes = Buffer.alloc(fileSize);
      const n = fileSize > 0 ? readSync(fd, bytes, 0, fileSize, 0) : 0;
      const lines = bytes.subarray(0, n).toString().split("\n");
      lines.pop(); // Ignore a partially appended line.
      for (const entry of historyRows(lines, managed)) {
        processRow(entry, true, updatedAt);
      }
    } else {
      // Stream prefix [scanStart, tailStart) by raw newline byte (0x0a) so multi-byte
      // UTF-8 characters split across 256 KiB chunk reads are never corrupted, skipping
      // huge tool outputs before parsing the final 4 MiB tail with tool summaries.
      const tailStart = fileSize - HISTORY_LIMIT;
      const scanStart = Math.max(0, fileSize - MAX_STREAM_SCAN_BYTES);
      prefixClipped = scanStart > 0;
      sawSkeletonPrefix = true;
      // Allow leading legacy managed snapshots without an opening task_started marker
      // to bind cleanly to the first task_complete.
      clipped = managed;
      let cursor = scanStart;
      let leftoverBytes: Buffer = Buffer.alloc(0);
      let dropCurrentLine = scanStart > 0;
      const chunkBuf = Buffer.alloc(STREAM_CHUNK_BYTES);

      while (cursor < tailStart) {
        const toRead = Math.min(STREAM_CHUNK_BYTES, tailStart - cursor);
        const n = readSync(fd, chunkBuf, 0, toRead, cursor);
        if (n <= 0) break;
        cursor += n;
        const slice = chunkBuf.subarray(0, n);
        let pos = 0;
        while (pos < slice.length) {
          const nl = slice.indexOf(10, pos);
          if (nl === -1) {
            if (!dropCurrentLine) {
              const tailPart = slice.subarray(pos);
              if (leftoverBytes.length + tailPart.length > MAX_PREFIX_LINE_BYTES) {
                leftoverBytes = Buffer.alloc(0);
                dropCurrentLine = true;
                if (current) turnFromSkeletonPrefix = true;
              } else {
                leftoverBytes = leftoverBytes.length
                  ? Buffer.concat([leftoverBytes, tailPart])
                  : Buffer.from(tailPart);
              }
            }
            break;
          }
          if (dropCurrentLine) {
            dropCurrentLine = false;
            leftoverBytes = Buffer.alloc(0);
            pos = nl + 1;
            continue;
          }
          const segment = slice.subarray(pos, nl);
          const lineBuf = leftoverBytes.length ? Buffer.concat([leftoverBytes, segment]) : segment;
          leftoverBytes = Buffer.alloc(0);
          pos = nl + 1;
          if (lineBuf.length === 0 || lineBuf.length > MAX_PREFIX_LINE_BYTES) {
            if (current && lineBuf.length > MAX_PREFIX_LINE_BYTES) turnFromSkeletonPrefix = true;
            continue;
          }
          const line = lineBuf.toString("utf8");
          if (!isSkeletonCandidateLine(line)) {
            if (current) turnFromSkeletonPrefix = true;
            continue;
          }
          try {
            processRow(object(parse(line)), false, updatedAt);
          } catch {
            /* ignore malformed prefix lines */
          }
        }
      }

      // Read the full 4 MiB tail and stitch any raw leftover prefix bytes before UTF-8 decoding.
      const tailBytes = Buffer.alloc(fileSize - tailStart);
      const tailRead = readSync(fd, tailBytes, 0, tailBytes.length, tailStart);
      const tailSlice = tailBytes.subarray(0, tailRead);
      const stitchedTail =
        !dropCurrentLine && leftoverBytes.length > 0
          ? Buffer.concat([leftoverBytes, tailSlice])
          : tailSlice;
      const tailRaw = stitchedTail.toString("utf8");
      const tailLines = tailRaw.split("\n");
      tailLines.pop(); // Ignore a partially appended trailing line.
      if (dropCurrentLine) {
        tailLines.shift();
        if (current) turnFromSkeletonPrefix = true;
      }
      for (const entry of historyRows(tailLines, managed)) {
        processRow(entry, true, updatedAt);
      }
    }
  } finally {
    closeSync(fd);
  }

  if (requestedTurn && !turns.some((entry) => entry.turnId === requestedTurn?.turnId)) {
    turns.unshift(requestedTurn);
  }

  const incompleteStatus = options?.incompleteStatus ?? "interrupted";
  const openTurn = current ? flushOpen(incompleteStatus, updatedAt) : undefined;

  // Synthesize chronological turns when a clipped history window has messages but no turn markers.
  const fallbackTurns: ConversationTurn[] = [];
  const fallbackTruncated = prefixClipped || sawSkeletonPrefix || fallbackMessagesTruncated;
  if (!turns.length && !openTurn && fallbackMessages.length) {
    let pending: { text: string; updatedAt?: string } | undefined;
    for (const msg of fallbackMessages) {
      if (msg.role === "user") {
        if (pending) {
          const { updatedAt: ts, timestampSource } = resolveTurnTimestamp(
            pending.updatedAt,
            undefined,
            updatedAt,
          );
          fallbackTurns.push({
            user: pending.text,
            reply: "",
            tools: [],
            stopReason: statusToStopReason(incompleteStatus),
            lastTurnStatus: incompleteStatus,
            completed: false,
            truncated: fallbackTruncated,
            updatedAt: ts,
            timestampSource,
          });
        }
        pending = { text: msg.text, ...(msg.updatedAt ? { updatedAt: msg.updatedAt } : {}) };
      } else {
        const { updatedAt: ts, timestampSource } = resolveTurnTimestamp(
          msg.updatedAt ?? pending?.updatedAt,
          undefined,
          updatedAt,
        );
        fallbackTurns.push({
          ...(pending ? { user: pending.text } : {}),
          reply: msg.text,
          tools: [],
          stopReason: "end_turn",
          lastTurnStatus: "completed",
          completed: true,
          truncated: fallbackTruncated,
          updatedAt: ts,
          timestampSource,
        });
        pending = undefined;
      }
    }
    if (pending) {
      const { updatedAt: ts, timestampSource } = resolveTurnTimestamp(
        pending.updatedAt,
        undefined,
        updatedAt,
      );
      fallbackTurns.push({
        user: pending.text,
        reply: "",
        tools: [],
        stopReason: statusToStopReason(incompleteStatus),
        lastTurnStatus: incompleteStatus,
        completed: false,
        truncated: fallbackTruncated,
        updatedAt: ts,
        timestampSource,
      });
    }
  }

  return { turns, ...(openTurn ? { openTurn } : {}), fallbackTurns };
}

function hasTurnContent(turn: ConversationTurn): boolean {
  return Boolean(turn.reply.trim() || turn.tools.length > 0);
}

/** Recover public output from a bounded native history window, without opening an owner. */
export function historyTurn(
  record: SessionRecord,
  requested?: string,
  options?: HistoryReadOptions,
): TurnResult | undefined {
  const { turns, openTurn } = parseHistory(record, options, requested);
  const completed = turns.filter((entry) => entry.completed);
  if (requested) {
    for (let i = completed.length - 1; i >= 0; i--) {
      const entry = completed[i];
      if (entry?.turnId === requested) return entry as TurnResult;
    }
    if (options?.includeIncomplete) {
      if (openTurn?.turnId === requested) return openTurn as TurnResult;
      for (let i = turns.length - 1; i >= 0; i--) {
        const entry = turns[i];
        if (entry?.turnId === requested) return entry as TurnResult;
      }
    }
    return undefined;
  }
  if (options?.includeIncomplete && openTurn && (hasTurnContent(openTurn) || !completed.length)) {
    return openTurn as TurnResult;
  }
  const lastCompleted = completed.at(-1);
  if (lastCompleted) return lastCompleted as TurnResult;
  if (options?.includeIncomplete) {
    const lastIncomplete = turns.at(-1);
    if (lastIncomplete) return lastIncomplete as TurnResult;
  }
  return undefined;
}

/** Recover all chronological public turns from a bounded native history window. */
export function historyAllTurns(
  record: SessionRecord,
  options?: HistoryReadOptions,
): ConversationTurn[] {
  const { turns, openTurn, fallbackTurns } = parseHistory(record, options);
  const all = options?.includeIncomplete
    ? [
        ...turns,
        ...(openTurn && (hasTurnContent(openTurn) || openTurn.user || !turns.length)
          ? [openTurn]
          : []),
      ]
    : turns.filter((entry) => entry.completed);
  return all.length ? all : fallbackTurns;
}

/** Recover recent chronological public turns from a bounded native history window. */
export function historyRecentTurns(
  record: SessionRecord,
  limit: number,
  options?: HistoryReadOptions,
): ConversationTurn[] {
  return historyAllTurns(record, options).slice(-Math.max(1, limit));
}

/**
 * Select the authoritative latest turn from a history summary using the same
 * preference rule as `historyTurn(..., { includeIncomplete: true })`:
 * - When a turn is actively running (`activeTurnId`), return the latest prior
 *   completed turn instead of treating the active turn as `lastTurnId`.
 * - When inactive/idle/released, prefer an unclosed trailing turn if it already
 *   persisted public output (assistant reply or tool call) or if no completed
 *   turn exists; otherwise fall back to `lastCompleted`.
 */
export function selectPreferredHistoryTurn(
  summary: LatestHistorySummary | undefined,
  options?: { activeTurnId?: string },
): LatestHistoryTurn | undefined {
  if (!summary) return undefined;
  const { latest, lastCompleted } = summary;
  if (options?.activeTurnId) {
    if (lastCompleted && lastCompleted.turnId !== options.activeTurnId) {
      return lastCompleted;
    }
    if (latest.turnId && latest.turnId !== options.activeTurnId && latest.completed) {
      return latest;
    }
    return undefined;
  }
  if (!latest.completed) {
    if (latest.hasPublicOutput || !lastCompleted) {
      return latest;
    }
    return lastCompleted;
  }
  return latest;
}

function normalizeSummaryStatus(status: string): LatestHistoryTurn["lastTurnStatus"] {
  if (
    status === "completed" ||
    status === "failed" ||
    status === "interrupted" ||
    status === "in_progress"
  ) {
    return status;
  }
  return "completed";
}

function summaryFromParsedHistory(parsed: ParsedHistory): LatestHistorySummary | undefined {
  let lastCompletedTurn: ConversationTurn | undefined;
  for (let i = parsed.turns.length - 1; i >= 0; i--) {
    const entry = parsed.turns[i];
    if (entry?.completed) {
      lastCompletedTurn = entry;
      break;
    }
  }
  const lastCompleted: LatestHistoryTurn | undefined = lastCompletedTurn
    ? {
        ...(lastCompletedTurn.turnId ? { turnId: lastCompletedTurn.turnId } : {}),
        lastTurnStatus: normalizeSummaryStatus(lastCompletedTurn.lastTurnStatus),
        completed: true,
        hasPublicOutput: true,
        updatedAt: lastCompletedTurn.updatedAt,
        timestampSource: lastCompletedTurn.timestampSource ?? "file_mtime",
      }
    : undefined;
  if (parsed.openTurn) {
    return {
      latest: {
        ...(parsed.openTurn.turnId ? { turnId: parsed.openTurn.turnId } : {}),
        lastTurnStatus: "in_progress",
        completed: false,
        hasPublicOutput: hasTurnContent(parsed.openTurn),
        updatedAt: parsed.openTurn.updatedAt,
        timestampSource: parsed.openTurn.timestampSource ?? "file_mtime",
      },
      ...(lastCompleted ? { lastCompleted } : {}),
    };
  }
  if (lastCompleted) {
    return { latest: lastCompleted, lastCompleted };
  }
  const lastTurn = parsed.turns.at(-1) ?? parsed.fallbackTurns.at(-1);
  if (lastTurn) {
    return {
      latest: {
        ...(lastTurn.turnId ? { turnId: lastTurn.turnId } : {}),
        lastTurnStatus: normalizeSummaryStatus(lastTurn.lastTurnStatus),
        completed: lastTurn.completed,
        hasPublicOutput: hasTurnContent(lastTurn),
        updatedAt: lastTurn.updatedAt,
        timestampSource: lastTurn.timestampSource ?? "file_mtime",
      },
    };
  }
  return undefined;
}

/** Fast bounded tail read of the latest turn identity, status, and timestamp. */
export function latestHistorySummary(record: SessionRecord): LatestHistorySummary | undefined {
  const path = source(record);
  if (!path) return undefined;
  const managed = record.reference?.source === "kite:harness";
  let fd = -1;
  let needFullBoundedScan = false;
  let fallbackSummary: LatestHistorySummary | undefined;
  try {
    fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const stat = fstatSync(fd);
    if (!stat.isFile() || stat.size <= 0) return undefined;
    const fileSize = stat.size;
    const fileMtimeIso = new Date(stat.mtimeMs).toISOString();
    let lastAnyTimestamp: string | undefined;

    for (const windowBytes of LATEST_SUMMARY_WINDOWS) {
      const start = Math.max(0, fileSize - windowBytes);
      const length = fileSize - start;
      const buf = Buffer.allocUnsafe(length);
      let offset = 0;
      while (offset < length) {
        const n = readSync(fd, buf, offset, length - offset, start + offset);
        if (n <= 0) break;
        offset += n;
      }
      let slice = buf.subarray(0, offset);
      if (start > 0) {
        const firstNl = slice.indexOf(0x0a);
        if (firstNl < 0) continue;
        slice = slice.subarray(firstNl + 1);
      }
      const rawLines = slice.toString("utf8").split("\n");
      rawLines.pop(); // Ignore a partially appended trailing line.

      let currentTurnId: string | undefined;
      let currentTurnTs: string | undefined;
      let currentHasPublicOutput = false;
      let lastCompleted: LatestHistoryTurn | undefined;

      for (const entry of historyRows(rawLines, managed)) {
        const entryTs = extractIsoTimestamp(entry);
        if (entryTs) lastAnyTimestamp = entryTs;
        const payload = optionalObject(entry.payload);
        if (entry.type === "event_msg") {
          const id = optionalString(payload.turn_id);
          if (!id) continue;
          if (payload.type === "task_started") {
            currentTurnId = id;
            currentTurnTs = entryTs;
            currentHasPublicOutput = false;
          } else if (payload.type === "task_complete" || payload.type === "task_aborted") {
            const status =
              payload.type === "task_aborted"
                ? "interrupted"
                : payload.failed || payload.error
                  ? "failed"
                  : "completed";
            const recordedTs = entryTs ?? (currentTurnId === id ? currentTurnTs : undefined);
            const { updatedAt, timestampSource } = resolveTurnTimestamp(
              recordedTs,
              id,
              fileMtimeIso,
            );
            lastCompleted = {
              turnId: id,
              lastTurnStatus: status,
              completed: true,
              hasPublicOutput: true,
              updatedAt,
              timestampSource,
            };
            currentTurnId = undefined;
            currentTurnTs = undefined;
            currentHasPublicOutput = false;
          }
          continue;
        }
        if (entry.type !== "response_item" || !currentTurnId) continue;
        if (payload.type === "message") {
          if (payload.role === "user") {
            if (publicText(payload.content).trim() && entryTs) {
              currentTurnTs = entryTs;
            }
          } else if (
            payload.role === "assistant" &&
            payload.channel !== "analysis" &&
            payload.phase !== "analysis"
          ) {
            if (publicText(payload.content).trim()) {
              currentHasPublicOutput = true;
              if (entryTs) currentTurnTs = entryTs;
            }
          }
        } else if (
          (payload.type === "function_call" ||
            payload.type === "custom_tool_call" ||
            payload.type === "function_call_output" ||
            payload.type === "custom_tool_call_output") &&
          typeof payload.call_id === "string"
        ) {
          currentHasPublicOutput = true;
          if (entryTs) currentTurnTs = entryTs;
        }
      }

      if (currentTurnId) {
        if (!currentHasPublicOutput && !lastCompleted && start > 0) {
          // Expand the tail window to recover an earlier completed turn for empty-tail fallback.
          continue;
        }
        const { updatedAt, timestampSource } = resolveTurnTimestamp(
          currentTurnTs,
          currentTurnId,
          fileMtimeIso,
        );
        return {
          latest: {
            turnId: currentTurnId,
            lastTurnStatus: "in_progress",
            completed: false,
            hasPublicOutput: currentHasPublicOutput,
            updatedAt,
            timestampSource,
          },
          ...(lastCompleted ? { lastCompleted } : {}),
        };
      }
      if (lastCompleted) {
        return { latest: lastCompleted, lastCompleted };
      }
      if (start === 0) break;
    }

    // When a turn spans beyond the 4 MiB tail window (e.g. a large tool output inside
    // an unclosed turn, or an empty trailing turn after a >4 MiB completed turn), fall
    // back to parseHistory's bounded 128 MiB skeleton prefix scan so turn identity matches
    // historyTurn / historyAllTurns instead of returning an identity-less timestamp.
    if (fileSize > HISTORY_LIMIT) {
      needFullBoundedScan = true;
    }
    fallbackSummary = lastAnyTimestamp
      ? {
          latest: {
            lastTurnStatus: "completed",
            completed: true,
            updatedAt: lastAnyTimestamp,
            timestampSource: "recorded",
          },
        }
      : {
          latest: {
            lastTurnStatus: "completed",
            completed: true,
            updatedAt: fileMtimeIso,
            timestampSource: "file_mtime",
          },
        };
  } catch {
    return undefined;
  } finally {
    if (fd >= 0) {
      try {
        closeSync(fd);
      } catch {
        /* ignore close errors */
      }
    }
  }
  if (needFullBoundedScan) {
    try {
      const parsedSummary = summaryFromParsedHistory(
        parseHistory(record, { includeIncomplete: true, incompleteStatus: "in_progress" }),
      );
      if (parsedSummary) return parsedSummary;
    } catch {
      /* fall through to fallbackSummary */
    }
  }
  return fallbackSummary;
}
