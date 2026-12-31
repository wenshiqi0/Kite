import { existsSync, rmSync } from "node:fs";
import { join } from "node:path";
import {
  array,
  check,
  type Json,
  type ObjectValue,
  object,
  SESSION_ID,
  type SessionRecord,
  type SessionSelection,
  sessionSelection,
} from "@kite/protocol";
import { ACP_READ_LIMIT } from "@kite/protocol/acp";
import { atomic, live, privateDir, readJson, startTicks } from "@kite/runtime";
import { type FollowUps, readFollowUps } from "./acp-questions";
import { catalogRoot, sessionDeleted } from "./catalog";
import {
  MAX_TODO_SESSION_STATE_BYTES,
  sanitizeTodoSessionContextState,
  type TodoSessionContextState,
} from "./kite-context";

export const acpStateDir = () => privateDir(join(catalogRoot(), "acp"));
export const wireBytes = (value: Json) => Buffer.byteLength(JSON.stringify(value));
export type TurnTimestampSource = "recorded" | "turn_id" | "file_mtime";
export type TurnResult = {
  turnId: string;
  reply: string;
  tools: ObjectValue[];
  stopReason: string;
  lastTurnStatus: string;
  truncated: boolean;
  updatedAt: string;
  timestampSource?: TurnTimestampSource;
  user?: string;
  completed?: boolean;
  selection?: SessionSelection;
  followUps?: FollowUps;
};
export type ConversationTurn = {
  turnId?: string;
  user?: string;
  reply: string;
  tools: ObjectValue[];
  stopReason: string;
  lastTurnStatus: string;
  completed: boolean;
  truncated: boolean;
  updatedAt: string;
  timestampSource?: TurnTimestampSource;
};
const RECENT_TURNS = 8;

export function headText(text: string, bytes: number): string {
  if (Buffer.byteLength(text) <= bytes) return text;
  const encoded = Buffer.from(text);
  let end = bytes;
  while (end > 0 && ((encoded[end] ?? 0) & 0xc0) === 0x80) end--;
  return encoded.subarray(0, end).toString();
}

export function tailText(text: string, bytes: number): string {
  if (Buffer.byteLength(text) <= bytes) return text;
  const encoded = Buffer.from(text);
  let start = encoded.length - bytes;
  while (start < encoded.length && ((encoded[start] ?? 0) & 0xc0) === 0x80) start++;
  return encoded.subarray(start).toString();
}

/** Work in JSON wire bytes, including quotes, escaping and UTF-8 characters. */
function fitText(text: string, budget: number): string {
  let lo = 0,
    hi = Math.min(Buffer.byteLength(text), budget);
  while (lo < hi) {
    const middle = Math.ceil((lo + hi) / 2);
    if (wireBytes(tailText(text, middle)) - 2 <= budget) lo = middle;
    else hi = middle - 1;
  }
  return tailText(text, lo);
}

function fitHeadText(text: string, budget: number): string {
  let lo = 0,
    hi = Math.min(Buffer.byteLength(text), budget);
  while (lo < hi) {
    const middle = Math.ceil((lo + hi) / 2);
    if (wireBytes(headText(text, middle)) - 2 <= budget) lo = middle;
    else hi = middle - 1;
  }
  return headText(text, lo);
}

export function boundedTurn(
  sessionId: string,
  turn: TurnResult,
  maxBytes: number,
  includeTools: boolean,
  extra?: ObjectValue,
) {
  const {
    tools,
    reply,
    user,
    completed: _completed,
    selection: _selection,
    followUps: _forms,
    ...meta
  } = turn;
  const result = {
    sessionId,
    ...meta,
    ...extra,
    ...(user ? { user: "" } : {}),
    reply: "",
    ...(includeTools ? { tools: [] as ObjectValue[] } : {}),
  };
  // Reserve the JSON-RPC envelope and request ID within the hard upper bound.
  const budget = Math.max(0, Math.min(maxBytes, ACP_READ_LIMIT - 2048) - wireBytes(result));
  let remaining = budget;
  if (user && "user" in result) {
    const userBudget = Math.min(remaining, Math.max(256, Math.floor(budget / 5)));
    const retainedUser = fitHeadText(user, userBudget);
    result.user = retainedUser;
    remaining -= wireBytes(retainedUser) - 2;
    result.truncated ||= retainedUser !== user;
  }
  if (result.tools) {
    let toolBytes = reply ? Math.floor(remaining / 3) : remaining;
    for (const tool of tools.toReversed()) {
      const base = { ...tool, output: "" };
      const overhead = wireBytes(base) + 1;
      if (overhead > toolBytes) break;
      const output = typeof tool.output === "string" ? tool.output : "";
      const retained = fitText(output, toolBytes - overhead);
      const entry = { ...base, output: retained };
      const bytes = wireBytes(entry) + 1;
      result.tools.unshift(entry);
      toolBytes -= bytes;
      remaining -= bytes;
      result.truncated ||= retained !== output;
    }
    result.truncated ||= result.tools.length !== tools.length;
  }
  result.reply = fitText(reply, Math.max(0, remaining));
  result.truncated ||= result.reply !== reply;
  return result;
}

export function boundedRecentTurns(
  envelope: ObjectValue,
  turns: ConversationTurn[],
  maxBytes: number,
  includeTools: boolean,
): ObjectValue {
  const base: ObjectValue = {
    ...envelope,
    truncated: turns.some((turn) => turn.truncated),
    turns: [] as ObjectValue[],
  };
  const totalLimit = Math.min(maxBytes, ACP_READ_LIMIT - 2048);
  let remaining = Math.max(0, totalLimit - wireBytes(base));
  const kept: ObjectValue[] = [];
  let truncated = Boolean(base.truncated);

  // Allocate newest-first so the latest turn always gets priority under tight byte budgets.
  const newestFirst = [...turns].reverse();
  for (let index = 0; index < newestFirst.length; index++) {
    const turn = newestFirst[index];
    if (!turn) continue;
    const remainingTurns = newestFirst.length - index;
    const shell: ObjectValue = {
      ...(turn.turnId ? { turnId: turn.turnId } : {}),
      status: turn.lastTurnStatus,
      stopReason: turn.stopReason,
      completed: turn.completed,
      updatedAt: turn.updatedAt,
      ...(turn.timestampSource ? { timestampSource: turn.timestampSource } : {}),
      ...(turn.user ? { user: "" } : {}),
      reply: "",
      ...(includeTools ? { tools: [] as ObjectValue[] } : {}),
    };
    const shellBytes = wireBytes(shell) + 1;
    if (shellBytes > remaining) {
      truncated = true;
      break;
    }
    // Give the latest turn up to 60% of remaining budget (or 100% if sole turn); spread the rest.
    const share =
      remainingTurns === 1
        ? remaining
        : index === 0
          ? Math.max(Math.floor(remaining * 0.55), Math.floor(remaining / remainingTurns))
          : Math.floor(remaining / remainingTurns);
    let turnBudget = Math.max(0, Math.min(remaining, share) - shellBytes);
    let turnTruncated = turn.truncated;

    if (turn.user) {
      const userCap = Math.min(turnBudget, Math.max(256, Math.floor(turnBudget / 4)));
      const retainedUser = fitHeadText(turn.user, userCap);
      shell.user = retainedUser;
      const used = wireBytes(retainedUser) - 2;
      turnBudget = Math.max(0, turnBudget - used);
      turnTruncated ||= retainedUser !== turn.user;
    }

    if (includeTools && Array.isArray(shell.tools)) {
      let toolBudget = turn.reply ? Math.floor(turnBudget / 3) : turnBudget;
      for (const tool of turn.tools.toReversed()) {
        const toolBase = { ...tool, output: "" };
        const overhead = wireBytes(toolBase) + 1;
        if (overhead > toolBudget) break;
        const output = typeof tool.output === "string" ? tool.output : "";
        const retained = fitText(output, toolBudget - overhead);
        const entry = { ...toolBase, output: retained };
        const bytes = wireBytes(entry) + 1;
        shell.tools.unshift(entry);
        toolBudget -= bytes;
        turnBudget = Math.max(0, turnBudget - bytes);
        turnTruncated ||= retained !== output;
      }
      turnTruncated ||= shell.tools.length !== turn.tools.length;
    }

    const retainedReply = fitText(turn.reply, turnBudget);
    shell.reply = retainedReply;
    turnTruncated ||= retainedReply !== turn.reply;

    const entryBytes = wireBytes(shell) + 1;
    if (entryBytes > remaining) {
      truncated = true;
      break;
    }
    remaining -= entryBytes;
    truncated ||= turnTruncated;
    kept.unshift(shell);
  }

  if (kept.length !== turns.length) truncated = true;
  return {
    ...envelope,
    truncated,
    turns: kept,
  };
}

const fileFor = (id: string, suffix: string, directory?: string) => {
  check(SESSION_ID.test(id), "invalid ACP session ID");
  return join(directory ?? acpStateDir(), id + suffix);
};
export function recentTurns(record: SessionRecord, directory?: string): TurnResult[] {
  const path = fileFor(record.id, "-turns.json", directory);
  if (!existsSync(path)) return [];
  return array(readJson(path, RECENT_TURNS * ACP_READ_LIMIT + 4096, true)).map((entry) => {
    const row = object(entry);
    check(
      typeof row.turnId === "string" &&
        typeof row.reply === "string" &&
        typeof row.stopReason === "string" &&
        typeof row.lastTurnStatus === "string" &&
        typeof row.truncated === "boolean" &&
        typeof row.updatedAt === "string",
      "invalid ACP turn projection",
    );
    return {
      turnId: row.turnId,
      ...(typeof row.user === "string" ? { user: row.user } : {}),
      reply: row.reply,
      stopReason: row.stopReason,
      lastTurnStatus: row.lastTurnStatus,
      truncated: row.truncated,
      updatedAt: row.updatedAt,
      ...(row.timestampSource === "recorded" ||
      row.timestampSource === "turn_id" ||
      row.timestampSource === "file_mtime"
        ? { timestampSource: row.timestampSource }
        : {}),
      tools: array(row.tools).map(object),
      ...(row.selection === undefined ? {} : { selection: sessionSelection(row.selection) }),
      ...(row.followUps === undefined ? {} : { followUps: readFollowUps(row.followUps) }),
    };
  });
}
export function saveTurn(record: SessionRecord, turn: TurnResult, directory?: string): void {
  if (directory === undefined && sessionDeleted(record)) return;
  const reserve = turn.followUps ? wireBytes(turn.followUps) + 128 : 0;
  const { sessionId: _, ...bounded } = boundedTurn(record.id, turn, ACP_READ_LIMIT - reserve, true);
  atomic(fileFor(record.id, "-turns.json", directory), [
    {
      ...bounded,
      selection: turn.selection,
      followUps: turn.followUps,
      tools: bounded.tools ?? [],
    },
    ...recentTurns(record, directory)
      .filter((entry) => entry.turnId !== turn.turnId)
      .slice(0, RECENT_TURNS - 1),
  ]);
}
export function discardTurnProjection(record: SessionRecord): void {
  if (!existsSync(join(catalogRoot(), "acp"))) return;
  for (const suffix of ["-turns.json", "-interaction.json", "-todo-ctx.json"]) {
    rmSync(fileFor(record.id, suffix), { force: true });
  }
}

export function readTodoContextState(
  record: SessionRecord,
  directory?: string,
): TodoSessionContextState | undefined {
  const path = fileFor(record.id, "-todo-ctx.json", directory);
  if (!existsSync(path)) return undefined;
  try {
    return sanitizeTodoSessionContextState(readJson(path, MAX_TODO_SESSION_STATE_BYTES, true));
  } catch {
    return undefined;
  }
}

export function writeTodoContextState(
  record: SessionRecord,
  state: TodoSessionContextState,
  directory?: string,
): void {
  if (directory === undefined && sessionDeleted(record)) return;
  atomic(fileFor(record.id, "-todo-ctx.json", directory), state as unknown as Json);
}

export interface DelegatedInteraction {
  kind: "approval" | "question";
  id: string;
  turnId?: string | undefined;
  command?: string;
  cwd?: string;
  question?: string;
}
export function writeDelegatedInteraction(
  record: SessionRecord,
  pending?: DelegatedInteraction,
  directory?: string,
): void {
  const path = fileFor(record.id, "-interaction.json", directory);
  if (pending) atomic(path, { pid: process.pid, ticks: startTicks(process.pid), pending });
  else rmSync(path, { force: true });
}
export function delegatedInteraction(
  record: SessionRecord,
  directory?: string,
): DelegatedInteraction | undefined {
  const path = fileFor(record.id, "-interaction.json", directory);
  let row: ObjectValue;
  try {
    row = object(readJson(path, ACP_READ_LIMIT, true));
  } catch {
    // The owner may resolve the request while another process is taking a snapshot.
    return;
  }
  const pending = object(row.pending);
  if (
    typeof row.pid !== "number" ||
    typeof row.ticks !== "string" ||
    !live(row.pid, row.ticks) ||
    (pending.kind !== "approval" && pending.kind !== "question") ||
    typeof pending.id !== "string"
  )
    return;
  return {
    kind: pending.kind,
    id: pending.id,
    ...(typeof pending.turnId === "string" ? { turnId: pending.turnId } : {}),
    ...(typeof pending.command === "string" ? { command: pending.command } : {}),
    ...(typeof pending.cwd === "string" ? { cwd: pending.cwd } : {}),
    ...(typeof pending.question === "string" ? { question: pending.question } : {}),
  };
}
