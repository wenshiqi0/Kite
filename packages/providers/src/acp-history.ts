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
import { type ConversationTurn, type TurnResult, tailText } from "./acp-state";
import { codexHistoryFiles, codexThread } from "./codex-storage";
import { harnessDirectory } from "./harness";
import { stripInjectedKiteContext } from "./kite-context";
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
      return new Date(ms).toISOString();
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

function pushBoundedText(target: string[], chunk: string): boolean {
  if (!chunk) return false;
  target.push(chunk);
  let total = 0;
  for (const part of target) total += Buffer.byteLength(part);
  if (total > MAX_BUFFERED_TEXT_BYTES) {
    const kept = tailText(target.join(""), MAX_BUFFERED_TEXT_BYTES);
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
  let pendingUpdatedAt: string | undefined;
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
          user.push(...pendingUser);
          pendingUser = [];
        }
        turnUpdatedAt = entryTs ?? pendingUpdatedAt;
        pendingUpdatedAt = undefined;
      } else if (payload.type === "task_complete" || payload.type === "task_aborted") {
        const matching = current === id || clipped;
        const userText = matching ? user.join("\n").trim() : "";
        const replyText = matching ? reply.join("") : "";
        const toolList = matching ? [...tools.values()] : [];
        const effectiveUpdatedAt =
          entryTs ??
          (matching ? turnUpdatedAt : undefined) ??
          uuidV7IsoTimestamp(id) ??
          fallbackUpdatedAt;
        const wasExactMatch = current === id;
        const hadSkeletonPrefix = turnFromSkeletonPrefix;
        const hadBufferTruncated = turnBufferTruncated;
        clipped = false;
        current = undefined;
        pendingUser = [];
        pendingUpdatedAt = undefined;
        resetTurnBuffers();
        const final = optionalString(payload.last_agent_message);
        const status =
          payload.type === "task_aborted"
            ? "interrupted"
            : payload.failed || payload.error
              ? "failed"
              : "completed";
        recordCompletedTurn({
          turnId: id,
          ...(userText ? { user: userText } : {}),
          reply: final || replyText,
          tools: toolList,
          stopReason: statusToStopReason(status),
          lastTurnStatus: status,
          completed: true,
          truncated: !wasExactMatch || prefixClipped || hadSkeletonPrefix || hadBufferTruncated,
          updatedAt: effectiveUpdatedAt,
        });
      }
      return;
    }
    if (entry.type !== "response_item") return;
    if (payload.type === "message") {
      if (payload.role === "user") {
        const text = stripInjectedKiteContext(publicText(payload.content)).trim();
        if (text) {
          fallbackMessages.push({
            role: "user",
            text,
            ...(entryTs ? { updatedAt: entryTs } : {}),
          });
          if (fallbackMessages.length > MAX_RETAINED_TURNS * 2) {
            fallbackMessages.splice(1, fallbackMessages.length - MAX_RETAINED_TURNS * 2);
          }
          if (current || clipped) {
            if (pushBoundedText(user, user.length ? `\n${text}` : text)) {
              turnBufferTruncated = true;
            }
            if (entryTs) turnUpdatedAt = entryTs;
          } else {
            pushBoundedText(pendingUser, text);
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
        id: tailText(payload.call_id, 128),
        type: "tool",
        command: tailText(name, 2048),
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
      tool.output = tailText(publicText(payload.output), 32 * 1024);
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
    const replyText = reply.join("");
    const toolList = [...tools.values()];
    return {
      turnId: current,
      ...(userText ? { user: userText } : {}),
      reply: replyText,
      tools: toolList,
      stopReason: statusToStopReason(status),
      lastTurnStatus: status,
      completed: false,
      truncated: prefixClipped || turnFromSkeletonPrefix || turnBufferTruncated,
      updatedAt: turnUpdatedAt ?? uuidV7IsoTimestamp(current) ?? fallbackUpdatedAt,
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
  const fallbackTruncated = prefixClipped || sawSkeletonPrefix;
  if (!turns.length && !openTurn && fallbackMessages.length) {
    let pending: { text: string; updatedAt?: string } | undefined;
    for (const msg of fallbackMessages) {
      if (msg.role === "user") {
        if (pending) {
          fallbackTurns.push({
            user: pending.text,
            reply: "",
            tools: [],
            stopReason: statusToStopReason(incompleteStatus),
            lastTurnStatus: incompleteStatus,
            completed: false,
            truncated: fallbackTruncated,
            updatedAt: pending.updatedAt ?? updatedAt,
          });
        }
        pending = { text: msg.text, ...(msg.updatedAt ? { updatedAt: msg.updatedAt } : {}) };
      } else {
        fallbackTurns.push({
          ...(pending ? { user: pending.text } : {}),
          reply: msg.text,
          tools: [],
          stopReason: "end_turn",
          lastTurnStatus: "completed",
          completed: true,
          truncated: fallbackTruncated,
          updatedAt: msg.updatedAt ?? pending?.updatedAt ?? updatedAt,
        });
        pending = undefined;
      }
    }
    if (pending) {
      fallbackTurns.push({
        user: pending.text,
        reply: "",
        tools: [],
        stopReason: statusToStopReason(incompleteStatus),
        lastTurnStatus: incompleteStatus,
        completed: false,
        truncated: fallbackTruncated,
        updatedAt: pending.updatedAt ?? updatedAt,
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

/** Recover recent chronological public turns from a bounded native history window. */
export function historyRecentTurns(
  record: SessionRecord,
  limit: number,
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
  const sourceTurns = all.length ? all : fallbackTurns;
  return sourceTurns.slice(-Math.max(1, limit));
}
