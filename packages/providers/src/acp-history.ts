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
import { historyRows } from "./managed-history";

const HISTORY_LIMIT = 4 * 1024 * 1024;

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

function parseHistory(record: SessionRecord, options?: HistoryReadOptions): ParsedHistory {
  const path = source(record);
  if (!path) return { turns: [], fallbackTurns: [] };
  const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  let data: string, mtime: number, offset: number;
  try {
    const stat = fstatSync(fd);
    if (!stat.isFile()) return { turns: [], fallbackTurns: [] };
    const bytes = Buffer.alloc(Math.min(stat.size, HISTORY_LIMIT));
    offset = stat.size - bytes.length;
    data = bytes.subarray(0, readSync(fd, bytes, 0, bytes.length, offset)).toString();
    mtime = stat.mtimeMs;
  } finally {
    closeSync(fd);
  }
  const lines = data.split("\n");
  lines.pop(); // Ignore a partially appended line.
  if (offset) lines.shift();
  const managed = record.reference?.source === "kite:harness";
  const updatedAt = new Date(mtime).toISOString();
  // In a clipped managed log, the first complete terminal owns the preceding
  // suffix even if its task_started marker was evicted by legacy snapshots.
  let clipped = managed && offset > 0;
  let current: string | undefined;
  let pendingUser: string[] = [];
  const user: string[] = [];
  const reply: string[] = [];
  const tools = new Map<string, ObjectValue>();
  const turns: ConversationTurn[] = [];
  const fallbackMessages: Array<{ role: "user" | "assistant"; text: string }> = [];

  const flushOpen = (
    status: "in_progress" | "interrupted" | "failed",
  ): ConversationTurn | undefined => {
    if (!current) return undefined;
    const userText = user.join("\n").trim();
    const replyText = reply.join("\n\n");
    const toolList = [...tools.values()];
    return {
      turnId: current,
      ...(userText ? { user: userText } : {}),
      reply: replyText,
      tools: toolList,
      stopReason: statusToStopReason(status),
      lastTurnStatus: status,
      completed: false,
      truncated: !!offset,
      updatedAt,
    };
  };

  for (const entry of historyRows(lines, managed)) {
    const payload = optionalObject(entry.payload);
    if (entry.type === "event_msg") {
      const id = optionalString(payload.turn_id);
      if (!id) continue;
      if (payload.type === "task_started") {
        if (current) {
          const prior = flushOpen("interrupted");
          if (prior && (prior.reply.trim() || prior.tools.length > 0 || prior.user)) {
            turns.push(prior);
          }
        }
        current = id;
        clipped = false;
        user.length = 0;
        if (pendingUser.length) {
          user.push(...pendingUser);
          pendingUser = [];
        }
        reply.length = 0;
        tools.clear();
      } else if (payload.type === "task_complete" || payload.type === "task_aborted") {
        const matching = current === id || clipped;
        const userText = matching ? user.join("\n").trim() : "";
        const replyText = matching ? reply.join("\n\n") : "";
        const toolList = matching ? [...tools.values()] : [];
        clipped = false;
        current = undefined;
        pendingUser = [];
        user.length = 0;
        reply.length = 0;
        tools.clear();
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
        turns.push({
          turnId: id,
          ...(userText ? { user: userText } : {}),
          reply: combinedReply,
          tools: toolList,
          stopReason: statusToStopReason(status),
          lastTurnStatus: status,
          completed: true,
          truncated: !matching || !!offset,
          updatedAt,
        });
      }
      continue;
    }
    if (entry.type !== "response_item") continue;
    if (payload.type === "message") {
      if (payload.role === "user") {
        const text = publicText(payload.content).trim();
        if (text) {
          fallbackMessages.push({ role: "user", text });
          if (current || clipped) user.push(text);
          else pendingUser.push(text);
        }
        continue;
      }
      if (
        payload.role === "assistant" &&
        payload.channel !== "analysis" &&
        payload.phase !== "analysis"
      ) {
        const text = publicText(payload.content);
        if (text) {
          fallbackMessages.push({ role: "assistant", text });
          if (current || clipped) reply.push(text);
        }
        continue;
      }
    }
    if (!clipped && !current) continue;
    if (
      (payload.type === "function_call" || payload.type === "custom_tool_call") &&
      typeof payload.call_id === "string"
    ) {
      const name = extractToolCommand(payload);
      if (tools.size >= 24) {
        const oldest = tools.keys().next().value;
        if (oldest) tools.delete(oldest);
      }
      tools.set(payload.call_id, {
        id: tailText(payload.call_id, 128),
        type: "tool",
        command: tailText(name, 2048),
        status: "in_progress",
      });
    } else if (
      (payload.type === "function_call_output" || payload.type === "custom_tool_call_output") &&
      typeof payload.call_id === "string"
    ) {
      const tool = tools.get(payload.call_id);
      if (!tool) continue;
      tool.status =
        payload.failed === true || (typeof payload.exitCode === "number" && payload.exitCode !== 0)
          ? "failed"
          : "completed";
      tool.output = tailText(publicText(payload.output), 32 * 1024);
      if (typeof payload.exitCode === "number") tool.exitCode = payload.exitCode;
    }
  }

  const incompleteStatus = options?.incompleteStatus ?? "interrupted";
  const openTurn = current ? flushOpen(incompleteStatus) : undefined;

  // Synthesize chronological turns when a clipped history window has messages but no turn markers.
  const fallbackTurns: ConversationTurn[] = [];
  if (!turns.length && !openTurn && fallbackMessages.length) {
    let pending: string | undefined;
    for (const msg of fallbackMessages) {
      if (msg.role === "user") {
        if (pending) {
          fallbackTurns.push({
            user: pending,
            reply: "",
            tools: [],
            stopReason: statusToStopReason(incompleteStatus),
            lastTurnStatus: incompleteStatus,
            completed: false,
            truncated: !!offset,
            updatedAt,
          });
        }
        pending = msg.text;
      } else {
        fallbackTurns.push({
          ...(pending ? { user: pending } : {}),
          reply: msg.text,
          tools: [],
          stopReason: "end_turn",
          lastTurnStatus: "completed",
          completed: true,
          truncated: !!offset,
          updatedAt,
        });
        pending = undefined;
      }
    }
    if (pending) {
      fallbackTurns.push({
        user: pending,
        reply: "",
        tools: [],
        stopReason: statusToStopReason(incompleteStatus),
        lastTurnStatus: incompleteStatus,
        completed: false,
        truncated: !!offset,
        updatedAt,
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
  const { turns, openTurn } = parseHistory(record, options);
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
