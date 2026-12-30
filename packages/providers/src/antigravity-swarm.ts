import {
  closeSync,
  existsSync,
  fstatSync,
  openSync,
  readdirSync,
  readSync,
  realpathSync,
  statSync,
} from "node:fs";
import { join, resolve as resolvePath, sep } from "node:path";
import { check, type Json, type ObjectValue, object, optionalString } from "@kite/protocol";
import { home, readJson, sha256 } from "@kite/runtime";
import { harnessDirectory, harnessInfo } from "./harness";
import {
  type AcpToolLocation,
  INLINE_TOOL_BYTES,
  normalizeAcpLocations,
  previewArguments,
} from "./tool-preview";

const ID_RE = /^[0-9a-f-]{8,}$/i;
const V1_REALM_RE = /^[A-Za-z0-9_-]{1,64}$/;
const V1_ACTOR_RE = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}(?:@[A-Za-z0-9][A-Za-z0-9_.-]{0,63})?$/;
const V1_LEAF_RE = /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/;
const MEMBER_NAME_RE = /^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;
const NAME_RUNE = /[\p{L}\p{Nd}_-]/u;
const ROLE_WORKER_RE = /^(?:narrator|monitor)(?:-\d+)?$/;
const DONE_PREFIX_RE = /^\s*(?:\*\*|\*|`|_)?\[done\](?:\*\*|\*|`|_)?[\s:,.–—-]*/i;
const STALL_TAG_RE = /[*`_]*\[stall\][*`_]*[\s:,.–—-]*/i;
const ASK_RE = /\?|？|could you|can you|please|ping me|waiting on|请确认|请你|能否/i;
const QUOTA_RE = /RESOURCE_EXHAUSTED|quota|\b429\b|exhausted your capacity|rate.?limit/i;
const BACKGROUND_TASK_RE = /background task with task id: (\S+)/;
const TASKS_STOPPED_RE =
  /^\[Notice\] All your (?:subagents and )?background tasks have been stopped/;
const SYSTEM_MSG_TAG = "\n<SYSTEM_MESSAGE>\n";
const MESSAGE_ENVELOPE_RE =
  /^\[Message\] (?:timestamp=\S+ )?sender=(\S+) (?:priority=\S+ )?content=([\s\S]*)$/;

const MAIN_CHANNEL = "main";
const DEFAULT_TAIL = 200;
const MAX_TAIL = 400;
const BOARD_CHUNK_BYTES = 64 * 1024;
const MAX_BOARD_LINE_BYTES = 1024 * 1024;
const MAX_BOARD_MESSAGE_TEXT = 256 * 1024;
const MAX_BOARD_PAGE_BYTES = 1_500_000;
const MAX_SNAPSHOT_BYTES = 1_900_000;
const MAX_SNAPSHOT_MEMBERS = 256;
const MAX_SNAPSHOT_THREADS = 64;
const MAX_SNAPSHOT_ALERTS = 64;
const MAX_SNAPSHOT_CHANNELS = 64;
const MAX_SNAPSHOT_EDGES = 512;
const MAX_JSON_BYTES = 512 * 1024;
const MAX_VIEW_BYTES = 64 * 1024;
const TRANSCRIPT_TAIL_BYTES = 512 * 1024;
const MEMBER_TRANSCRIPT_BYTES = 1024 * 1024;
const MAX_MEMBER_ITEMS = 120;
const STUCK_MS = 10 * 60 * 1000;
const STEP_ERROR_SETTLE_MS = 60 * 1000;
const ETAG_VERSION = "v2";

const BOARD_ACTIVITY: Record<string, string> = {
  swarm_wait: "Waiting for posts",
  read_board: "Reading the board",
  post_message: "Posting to the board",
};

interface FileStat {
  mtime: number;
  size: number;
  ino: number;
}

interface RawMember {
  conversation_id?: string;
  role?: string;
  model?: string;
  applied_model?: string;
  desired_model?: string;
  workspace_mode?: string;
  wake_mode?: string;
  wait_since?: number;
  last_read_seq?: number;
  killed?: boolean;
  channels?: string[] | null;
}

interface RawBoardRow {
  seq?: number;
  agent?: string;
  text?: string;
  time?: string;
  channel?: string;
  control?: ObjectValue;
}

export interface SwarmActivityTool {
  name: string;
  arguments: string;
  title?: string;
  kind?: string;
  locations?: AcpToolLocation[];
}

interface TranscriptSummary {
  steps: number;
  activity: string;
  activityKind: "tool" | "thinking" | "";
  activityTool: SwarmActivityTool | null;
  idle: boolean;
  replied: boolean;
  replyAsk: string;
  mtimeMs: number;
  lastType: string;
  lastStatus: string;
  lastError: string;
}

export interface SwarmGoal {
  title: string;
  line: string;
}

export interface SwarmPhase {
  label: string;
  index: number;
  total: number;
}

export interface SwarmCounts {
  active: number;
  waiting: number;
  killed: number;
  done_tasks: number;
  total_tasks: number;
}

export interface SwarmChannel {
  name: string;
  topic: string;
  archived: boolean;
  message_count: number;
}

export interface SwarmMember {
  name: string;
  conversation_id: string;
  role: string;
  status: "working" | "waiting" | "waiting_on" | "needs_you" | "issue" | "killed";
  waiting_on: string | null;
  parked: boolean;
  wake_mode: string;
  model: string;
  workspace_mode: string;
  killed: boolean;
  system_role: boolean;
  task_title: string;
  steps: number;
  posts: number;
  unread: number;
  last_read_seq: number;
  last_post_seq: number;
  last_post_time: string;
  activity: string;
  activity_kind: string;
  activity_tool: SwarmActivityTool | null;
  issue_kind: string | null;
  issue_detail: string | null;
  updated_ms: number;
}

export interface SwarmTask {
  id: string;
  title: string;
  owner: string;
  state: "done" | "running" | "blocked" | "queued";
  note: string;
  live_activity: string | null;
}

export interface SwarmThread {
  id: string;
  title: string;
  goal: string;
  state: "needs" | "waiting" | "stuck" | "running" | "queued" | "done";
  done_count: number;
  total_count: number;
  members: string[];
  tasks: SwarmTask[];
}

export interface SwarmAlert {
  id: string;
  kind: string;
  severity: string;
  title: string;
  detail: string;
  member: string | null;
  seq: number | null;
}

export interface SwarmMessage {
  seq: number;
  agent: string;
  text: string;
  time: string;
  time_ms: number;
  channel: string;
  mentions: string[];
  is_broadcast: boolean;
  is_done: boolean;
  is_control: boolean;
}

export interface SwarmEdge {
  from: string;
  to: string;
  count: number;
  direct: number;
  via_all: number;
}

export interface SwarmSnapshot {
  status: "ready" | "empty" | "unchanged";
  etag: string;
  swarm_id: string;
  title: string;
  conversation_id: string;
  current_member: string;
  head_seq: number;
  finished: boolean;
  updated_ms: number;
  goal: SwarmGoal | null;
  headline: string;
  phase: SwarmPhase | null;
  counts: SwarmCounts;
  channels: SwarmChannel[];
  members: SwarmMember[];
  threads: SwarmThread[];
  alerts: SwarmAlert[];
  messages: SwarmMessage[];
  messages_offset: number;
  total_messages: number;
  unread_after_seq: number;
  edges: SwarmEdge[];
}

export interface SwarmMemberTranscriptItem {
  id: string;
  role: "user" | "assistant" | "tool" | "error";
  text: string;
  intermediate: boolean;
  tool?: {
    name: string;
    arguments: string;
    output: string;
    complete: boolean;
    failed: boolean;
  };
}

export interface SwarmMemberTranscript {
  member: string;
  conversation_id: string;
  items: SwarmMemberTranscriptItem[];
  has_older: boolean;
}

function isQualifiedId(id: string): boolean {
  if (!id.startsWith("v1/") || id.includes("..")) return false;
  const parts = id.split("/");
  return (
    parts.length === 4 &&
    V1_REALM_RE.test(parts[1] ?? "") &&
    V1_ACTOR_RE.test(parts[2] ?? "") &&
    V1_LEAF_RE.test(parts[3] ?? "")
  );
}

function isValidConversationId(id: string): boolean {
  return Boolean(id) && (ID_RE.test(id) || isQualifiedId(id));
}

function statOf(path: string): FileStat {
  try {
    const info = statSync(path);
    return { mtime: Math.trunc(info.mtimeMs), size: info.size, ino: info.ino };
  } catch {
    return { mtime: 0, size: -1, ino: 0 };
  }
}

function brainPrefix(appData: string): string {
  try {
    const real = realpathSync(join(appData, "brain"));
    return real.endsWith(sep) ? real : `${real}${sep}`;
  } catch {
    return "";
  }
}

function withinBrain(appData: string, targetPath: string, fileOnly = false): boolean {
  const prefix = brainPrefix(appData);
  if (!prefix || !targetPath) return false;
  try {
    const info = statSync(targetPath);
    if (fileOnly && !info.isFile()) return false;
    return realpathSync(targetPath).startsWith(prefix);
  } catch {
    return false;
  }
}

function brainPath(appData: string, convId: string, ...rel: string[]): string | null {
  if (!appData || !isValidConversationId(convId)) return null;
  const root = resolvePath(appData, "brain");
  const sub = resolvePath(root, ...convId.split("/"));
  const rootPrefix = root.endsWith(sep) ? root : `${root}${sep}`;
  return sub.startsWith(rootPrefix) ? join(sub, ...rel) : null;
}

function readBoundedText(path: string, maxBytes: number): string | null {
  let fd = -1;
  try {
    fd = openSync(path, "r");
    const info = fstatSync(fd);
    if (!info.isFile() || info.size < 0 || info.size > maxBytes) return null;
    const buf = Buffer.allocUnsafe(info.size);
    let offset = 0;
    while (offset < info.size) {
      const n = readSync(fd, buf, offset, info.size - offset, offset);
      if (n <= 0) break;
      offset += n;
    }
    return buf.subarray(0, offset).toString("utf8");
  } catch {
    return null;
  } finally {
    if (fd >= 0) {
      try {
        closeSync(fd);
      } catch {
        /* ignore close errors */
      }
    }
  }
}

function readBoundedTail(
  path: string,
  maxBytes: number,
): { text: string; truncated: boolean; mtimeMs: number } | null {
  let fd = -1;
  try {
    fd = openSync(path, "r");
    const info = fstatSync(fd);
    if (!info.isFile() || info.size <= 0) return null;
    const start = Math.max(0, info.size - maxBytes);
    const length = info.size - start;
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
      if (firstNl < 0) return null;
      slice = slice.subarray(firstNl + 1);
    }
    return {
      text: slice.toString("utf8"),
      truncated: start > 0,
      mtimeMs: Math.trunc(info.mtimeMs),
    };
  } catch {
    return null;
  } finally {
    if (fd >= 0) {
      try {
        closeSync(fd);
      } catch {
        /* ignore close errors */
      }
    }
  }
}

function parseJsonObject(text: string | null): ObjectValue | null {
  if (!text) return null;
  try {
    const parsed = JSON.parse(text) as unknown;
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? (parsed as ObjectValue)
      : null;
  } catch {
    return null;
  }
}

function candidateAppDataDirs(): string[] {
  const seen = new Set<string>();
  const dirs: string[] = [];
  const add = (dir: string | undefined) => {
    if (!dir) return;
    const resolved = resolvePath(dir);
    if (seen.has(resolved) || !existsSync(join(resolved, "brain"))) return;
    seen.add(resolved);
    dirs.push(resolved);
  };
  add(process.env.KITE_ANTIGRAVITY_DATA_DIR);
  add(process.env.ANTIGRAVITY_CLI_DATA_DIR);
  add(process.env.ANTIGRAVITY_APP_DATA_DIR);
  add(join(home(), ".gemini", "antigravity-cli"));
  const geminiRoot = join(home(), ".gemini");
  try {
    for (const entry of readdirSync(geminiRoot, { withFileTypes: true })) {
      if (entry.isDirectory()) add(join(geminiRoot, entry.name));
    }
  } catch {
    /* ignore missing ~/.gemini */
  }
  return dirs;
}

function resolveNativeSessionId(thread: string): string | null {
  const dir = harnessDirectory(thread);
  const info = harnessInfo(readJson(join(dir, "session.json")));
  check(info.provider === "antigravity", "session is not an Antigravity harness");
  const nativeFile = join(dir, "native.json");
  if (!existsSync(nativeFile)) return null;
  try {
    const saved = object(readJson(nativeFile));
    const sessionId = optionalString(saved.sessionId).trim();
    return isValidConversationId(sessionId) ? sessionId : null;
  } catch {
    return null;
  }
}

function locateSwarm(conversationId: string): {
  appData: string;
  swarmDir: string;
  swarmId: string;
  currentMember: string;
  roster: ObjectValue;
} | null {
  const dirs = candidateAppDataDirs();
  // 1. Direct coordinator match.
  for (const appData of dirs) {
    const swarmDir = brainPath(appData, conversationId, ".system_generated", "swarm");
    if (!swarmDir) continue;
    const membersFile = join(swarmDir, "members.json");
    if (!withinBrain(appData, membersFile, true)) continue;
    const roster = parseJsonObject(readBoundedText(membersFile, MAX_JSON_BYTES));
    if (!roster || typeof roster.members !== "object" || !roster.members) continue;
    return {
      appData,
      swarmDir,
      swarmId: conversationId,
      currentMember: memberNameForConversation(roster, conversationId) || "coordinator",
      roster,
    };
  }
  // 2. Worker conversation fallback: scan brain dirs for a roster containing conversationId.
  for (const appData of dirs) {
    const brainRoot = join(appData, "brain");
    let entries: string[];
    try {
      entries = readdirSync(brainRoot);
    } catch {
      continue;
    }
    for (const entry of entries) {
      if (!ID_RE.test(entry)) continue;
      const swarmDir = brainPath(appData, entry, ".system_generated", "swarm");
      if (!swarmDir) continue;
      const membersFile = join(swarmDir, "members.json");
      if (!withinBrain(appData, membersFile, true)) continue;
      const roster = parseJsonObject(readBoundedText(membersFile, MAX_JSON_BYTES));
      if (!roster) continue;
      const member = memberNameForConversation(roster, conversationId);
      if (member) {
        return { appData, swarmDir, swarmId: entry, currentMember: member, roster };
      }
    }
  }
  return null;
}

function memberNameForConversation(roster: ObjectValue, conversationId: string): string | null {
  const members =
    roster.members && typeof roster.members === "object" && !Array.isArray(roster.members)
      ? (roster.members as Record<string, unknown>)
      : {};
  for (const [name, raw] of Object.entries(members)) {
    if (raw && typeof raw === "object" && (raw as RawMember).conversation_id === conversationId) {
      return name;
    }
  }
  return null;
}

function roleOf(name: string, m: RawMember): string {
  const r = typeof m.role === "string" ? m.role.trim() : "";
  if (r && r !== "worker") return r;
  const match = /^(narrator|monitor)(?:-\d+)?$/.exec(name);
  return match?.[1] ?? (r || "worker");
}

function isSystemRole(name: string, m: RawMember): boolean {
  const r = roleOf(name, m);
  return (r !== "worker" && r !== "coordinator") || ROLE_WORKER_RE.test(name);
}

function namedToken(lowerText: string, lowerName: string): boolean {
  if (!lowerName) return false;
  for (let i = lowerText.indexOf("@"); i >= 0; i = lowerText.indexOf("@", i + 1)) {
    if (i > 0) {
      const before = [...lowerText.slice(Math.max(0, i - 2), i)].pop() ?? "";
      if (NAME_RUNE.test(before)) continue;
    }
    if (!lowerText.startsWith(lowerName, i + 1)) continue;
    const j = i + 1 + lowerName.length;
    if (j >= lowerText.length) return true;
    const nextCode = lowerText.codePointAt(j);
    if (nextCode === undefined || !NAME_RUNE.test(String.fromCodePoint(nextCode))) return true;
  }
  return false;
}

function named(lowerText: string, lowerName: string): boolean {
  if (namedToken(lowerText, lowerName)) return true;
  const match = /^(.+)-\d+$/.exec(lowerName);
  return match?.[1] ? namedToken(lowerText, match[1]) : false;
}

function mentionsOf(text: string, names: string[]): { mentions: string[]; all: boolean } {
  const lower = text.toLowerCase();
  return {
    mentions: names.filter((n) => named(lower, n.toLowerCase())),
    all: named(lower, "all"),
  };
}

function unquote(value: unknown): string {
  if (typeof value !== "string") return value == null ? "" : String(value);
  const s = value.trim();
  if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
    try {
      return String(JSON.parse(s));
    } catch {
      return s.slice(1, -1);
    }
  }
  return s;
}

function oneLine(text: string, maxLen = 96): string {
  const out = text
    .replace(/`([^`]+)`/g, "$1")
    .replace(/\*\*([^*]+)\*\*/g, "$1")
    .replace(/\s+/g, " ")
    .trim();
  return out.length > maxLen ? `${out.slice(0, maxLen - 1).trimEnd()}…` : out;
}

function normalizedSwarmArgs(raw: unknown): string {
  if (typeof raw === "string") return raw;
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return "{}";
  const cleaned: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(raw as Record<string, unknown>)) {
    cleaned[key] = typeof value === "string" ? unquote(value) : value;
  }
  return JSON.stringify(cleaned);
}

function swarmToolActivity(tc: Record<string, unknown>): {
  activity: string;
  activityTool: SwarmActivityTool | null;
} | null {
  const name = typeof tc.name === "string" ? tc.name.trim() : "";
  if (!name) return null;
  const board = BOARD_ACTIVITY[name];
  if (board) return { activity: board, activityTool: null };
  const rawArgs = normalizedSwarmArgs(tc.args);
  const boundedArgs =
    Buffer.byteLength(rawArgs, "utf8") <= INLINE_TOOL_BYTES
      ? rawArgs
      : JSON.stringify(previewArguments(rawArgs, name));
  const title =
    typeof tc.title === "string" && tc.title.trim() ? oneLine(tc.title, 160) : undefined;
  const kind = typeof tc.kind === "string" && tc.kind.trim() ? tc.kind.trim() : undefined;
  const locations = normalizeAcpLocations(tc.locations as Json | undefined);
  return {
    activity: "",
    activityTool: {
      name,
      arguments: boundedArgs,
      ...(title ? { title } : {}),
      ...(kind ? { kind } : {}),
      ...(locations ? { locations } : {}),
    },
  };
}

function thinkingHeading(thinking: unknown): string {
  if (typeof thinking !== "string") return "";
  const matches = [...thinking.matchAll(/(?:^|\n)\s*\*\*([^*\n]{3,96})\*\*\s*(?=\n|$)/g)];
  const last = matches[matches.length - 1]?.[1];
  return last ? oneLine(last) : "";
}

function stopFromSystemStep(stepContent: string): { all: boolean; taskId: string } | null {
  let body = stepContent;
  if (body.startsWith("The following is a <SYSTEM_MESSAGE>")) {
    const idx = body.indexOf(SYSTEM_MSG_TAG);
    if (idx >= 0) body = body.slice(idx + SYSTEM_MSG_TAG.length);
  }
  const match = MESSAGE_ENVELOPE_RE.exec(body);
  if (!match) return null;
  const sender = match[1] ?? "";
  const content = match[2] ?? "";
  return {
    all: sender === "system" && TASKS_STOPPED_RE.test(content),
    taskId: sender && content.startsWith(`Task id "${sender}" `) ? sender : "",
  };
}

function turnEnded(steps: Record<string, unknown>[]): boolean {
  const results: Record<string, unknown>[] = [];
  for (let i = steps.length - 1; i >= 0; i--) {
    const step = steps[i];
    if (!step) return false;
    if (step.type === "GENERIC") {
      results.unshift(step);
      continue;
    }
    if (step.type !== "PLANNER_RESPONSE") return false;
    const calls = Array.isArray(step.tool_calls) ? step.tool_calls : [];
    if (calls.length === 0) return results.length === 0;
    const waitIdx = calls.findIndex(
      (c) => c && typeof c === "object" && (c as Record<string, unknown>).name === "swarm_wait",
    );
    return (
      waitIdx >= 0 &&
      results.length >= calls.length &&
      String(results[waitIdx]?.status ?? "") === "DONE"
    );
  }
  return false;
}

function finalReply(steps: Record<string, unknown>[]): string | null {
  const last = steps[steps.length - 1];
  if (!last || last.type !== "PLANNER_RESPONSE") return null;
  const calls = Array.isArray(last.tool_calls) ? last.tool_calls : [];
  return calls.length === 0 ? String(last.content ?? "") : null;
}

function replyQuestion(text: string): string {
  const plain = text
    .replace(/```[\s\S]*?```/g, " ")
    .replace(/^[ \t]*<details\b[\s\S]*?<\/details>/gim, " ")
    .replace(/^[ \t]*>.*$/gm, " ")
    .replace(/^[ \t]*\|.*\|[ \t]*$/gm, " ")
    .replace(/^[ \t]*#{1,6}\s+.*$/gm, " ")
    .replace(/`([^`\n]*)`/g, (_, s: string) => s.replace(/[?？]/g, ""))
    .replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1")
    .replace(/https?:\/\/\S+/g, " ")
    .replace(/"[^"\n]*"|“[^”\n]*”/g, " ")
    .replace(/\*\*|__/g, "");
  const questions = plain
    .split(/\n+|(?<=[.!?。！？])\s+/)
    .map((line) => line.replace(/^[\s*-]+/, "").trim())
    .filter((line) => /[?？]$/.test(line) && line.length > 3);
  const last = questions[questions.length - 1];
  return last ? oneLine(last, 200) : "";
}

function backgroundCommands(
  steps: Record<string, unknown>[],
): Array<[string, { activity: string; activityTool: SwarmActivityTool | null }]> {
  const running = new Map<string, { activity: string; activityTool: SwarmActivityTool | null }>();
  let calls: Record<string, unknown>[] = [];
  let plannerIndex = Number.NaN;
  let results = 0;
  for (const step of steps) {
    const content = typeof step.content === "string" ? step.content : "";
    if (step.type === "PLANNER_RESPONSE") {
      calls = Array.isArray(step.tool_calls)
        ? (step.tool_calls.filter((v) => v && typeof v === "object") as Record<string, unknown>[])
        : [];
      plannerIndex = typeof step.step_index === "number" ? step.step_index : Number.NaN;
      results = 0;
    } else if (step.type === "GENERIC") {
      const byIndex = Number.isInteger(step.step_index) && Number.isInteger(plannerIndex);
      const callIdx = byIndex ? Number(step.step_index) - plannerIndex - 1 : results;
      const call = calls[callIdx];
      results++;
      if (call && call.name === "manage_task" && step.status === "DONE") {
        const args =
          call.args && typeof call.args === "object" ? (call.args as Record<string, unknown>) : {};
        if (unquote(args.Action) === "kill") {
          const killed = unquote(args.TaskId);
          for (const id of [...running.keys()]) {
            if (id === killed || id.endsWith(`/${killed}`)) running.delete(id);
          }
        }
      }
      const id = step.status === "RUNNING" ? (BACKGROUND_TASK_RE.exec(content)?.[1] ?? "") : "";
      if (id && call && call.name === "run_command") {
        const args =
          call.args && typeof call.args === "object" ? (call.args as Record<string, unknown>) : {};
        if (unquote(args.IsDaemon) !== "true") {
          const info = swarmToolActivity(call);
          if (info) running.set(id, info);
        }
      }
    } else if (step.type === "SYSTEM_MESSAGE") {
      const stop = stopFromSystemStep(content);
      if (stop?.all) running.clear();
      if (stop?.taskId) running.delete(stop.taskId);
    }
  }
  return [...running.entries()];
}

function activeBackgroundCommands(
  appData: string,
  convId: string,
  commands: Array<[string, { activity: string; activityTool: SwarmActivityTool | null }]>,
): Array<[string, { activity: string; activityTool: SwarmActivityTool | null }]> {
  const dir = brainPath(appData, convId, ".system_generated", "messages");
  const undelivered = dir ? join(dir, "undelivered") : null;
  if (!dir || !undelivered || !withinBrain(appData, undelivered)) return commands;
  let ids: string[];
  try {
    ids = readdirSync(undelivered);
  } catch {
    return commands;
  }
  const active = new Set(commands.map(([taskId]) => taskId));
  for (const id of ids) {
    if (!id || id.startsWith(".") || id.includes("/") || id.includes("\\")) continue;
    const msgFile = join(dir, `${id}.json`);
    if (!withinBrain(appData, msgFile, true)) continue;
    const msg = parseJsonObject(readBoundedText(msgFile, MAX_JSON_BYTES));
    if (!msg) continue;
    const sender = typeof msg.sender === "string" ? msg.sender : "";
    const content = typeof msg.content === "string" ? msg.content : "";
    if (sender === "system" && TASKS_STOPPED_RE.test(content)) return [];
    if (
      sender &&
      content.startsWith(`Task id "${sender}" `) &&
      active.delete(sender) &&
      !active.size
    ) {
      return [];
    }
  }
  return active.size === commands.length ? commands : commands.filter(([id]) => active.has(id));
}

function summarizeTranscript(appData: string, convId: string): TranscriptSummary | null {
  const path = brainPath(appData, convId, ".system_generated", "logs", "transcript.jsonl");
  if (!path || !withinBrain(appData, path, true)) return null;
  const tail = readBoundedTail(path, TRANSCRIPT_TAIL_BYTES);
  if (!tail) return null;
  const steps: Record<string, unknown>[] = [];
  for (const line of tail.text.split("\n")) {
    if (!line.trim()) continue;
    try {
      const parsed = JSON.parse(line) as unknown;
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        steps.push(parsed as Record<string, unknown>);
      }
    } catch {
      /* ignore torn trailing line */
    }
  }
  if (!steps.length) return null;
  let totalSteps = steps.length;
  let activity = "";
  let activityKind: "tool" | "thinking" | "" = "";
  let activityTool: SwarmActivityTool | null = null;
  let lastType = "";
  let lastStatus = "";
  let lastError = "";
  for (let i = steps.length - 1; i >= 0; i--) {
    const step = steps[i];
    if (!step) continue;
    if (!lastType) {
      if (typeof step.step_index === "number" && step.step_index >= 0) {
        totalSteps = Math.max(totalSteps, Math.floor(step.step_index) + 1 + (steps.length - 1 - i));
      }
      lastType = String(step.type ?? "");
      lastStatus = String(step.status ?? "");
      lastError = typeof step.error === "string" ? oneLine(step.error, 240) : "";
    }
    if (step.type === "USER_INPUT") break;
    if (step.type !== "PLANNER_RESPONSE") continue;
    const calls = Array.isArray(step.tool_calls)
      ? (step.tool_calls.filter((v) => v && typeof v === "object") as Record<string, unknown>[])
      : [];
    if (calls.some((tc) => tc.name === "swarm_wait")) break;
    let toolActivity: { activity: string; activityTool: SwarmActivityTool | null } | null = null;
    for (let j = calls.length - 1; j >= 0; j--) {
      const desc = swarmToolActivity(calls[j] ?? {});
      if (desc) {
        toolActivity = desc;
        break;
      }
    }
    const heading = thinkingHeading(step.thinking);
    if (toolActivity) {
      activity = toolActivity.activity;
      activityTool = toolActivity.activityTool;
      activityKind = "tool";
      break;
    }
    if (heading) {
      activity = heading;
      activityTool = null;
      activityKind = "thinking";
      break;
    }
  }
  let idle = turnEnded(steps);
  const reply = finalReply(steps);
  const replied = reply !== null;
  const replyAsk = replied ? replyQuestion(reply) : "";
  if (idle && !replyAsk) {
    const bg = activeBackgroundCommands(appData, convId, backgroundCommands(steps));
    if (bg.length > 0) {
      idle = false;
      const latestBg = bg[bg.length - 1]?.[1];
      if (latestBg) {
        activity = latestBg.activity;
        activityTool = latestBg.activityTool;
      }
      activityKind = "tool";
    }
  }
  return {
    steps: totalSteps,
    activity,
    activityKind,
    activityTool,
    idle,
    replied,
    replyAsk,
    mtimeMs: tail.mtimeMs,
    lastType,
    lastStatus,
    lastError,
  };
}

function boardTimeMs(t: string): number {
  if (!t) return 0;
  const ms = Date.parse(t.replace(" ", "T"));
  return Number.isFinite(ms) ? Math.trunc(ms) : 0;
}

function cleanNote(text: string): string {
  const cleaned = text
    .replace(DONE_PREFIX_RE, "")
    .replace(/^((?:@[#A-Za-z0-9_-]+[\s,:–—-]*)+)/, "")
    .replace(/\*\*|__|`/g, "")
    .replace(/\s+/g, " ")
    .trim();
  const firstLine = cleaned.split(/\n/)[0] ?? "";
  return oneLine(firstLine, 120);
}

function emptySnapshot(conversationId: string): SwarmSnapshot {
  return {
    status: "empty",
    etag: conversationId ? `empty:${conversationId}` : "empty",
    swarm_id: "",
    title: "",
    conversation_id: conversationId,
    current_member: "",
    head_seq: 0,
    finished: false,
    updated_ms: 0,
    goal: null,
    headline: "",
    phase: null,
    counts: { active: 0, waiting: 0, killed: 0, done_tasks: 0, total_tasks: 0 },
    channels: [],
    members: [],
    threads: [],
    alerts: [],
    messages: [],
    messages_offset: 0,
    total_messages: 0,
    unread_after_seq: 0,
    edges: [],
  };
}

interface MemberPostSummary {
  seq: number;
  time: string;
  time_ms: number;
  mentions: string[];
  is_broadcast: boolean;
  is_done: boolean;
  hasAsk: boolean;
  note: string;
}

interface MonitorStallSummary {
  seq: number;
  agent: string;
  title: string;
}

interface BoardWindowEntry {
  index: number;
  msg: SwarmMessage;
  jsonBytes: number;
}

function matchesEtag(clientEtag: string | undefined, fileHash: string, nowMs: number): boolean {
  if (!clientEtag) return false;
  if (clientEtag === fileHash) return true;
  const sepIdx = clientEtag.indexOf(":");
  if (sepIdx <= 0 || clientEtag.indexOf(":", sepIdx + 1) >= 0) return false;
  if (clientEtag.slice(0, sepIdx) !== fileHash) return false;
  const expiresStr = clientEtag.slice(sepIdx + 1);
  if (!/^\d+$/.test(expiresStr)) return false;
  const expiresMs = Number(expiresStr);
  return Number.isSafeInteger(expiresMs) && nowMs < expiresMs;
}

function streamBoardLines(path: string, onLine: (line: string) => void): void {
  let fd = -1;
  try {
    fd = openSync(path, "r");
    const info = fstatSync(fd);
    if (!info.isFile() || info.size <= 0) return;
    const fileSize = info.size;
    const chunk = Buffer.allocUnsafe(Math.min(BOARD_CHUNK_BYTES, fileSize));
    let pos = 0;
    let lineParts: Buffer[] = [];
    let lineBytes = 0;
    let lineOversized = false;

    while (pos < fileSize) {
      const toRead = Math.min(chunk.length, fileSize - pos);
      const n = readSync(fd, chunk, 0, toRead, pos);
      if (n <= 0) break;
      pos += n;
      const view = chunk.subarray(0, n);

      let start = 0;
      while (start < n) {
        const nl = view.indexOf(0x0a, start);
        const end = nl >= 0 ? nl : n;
        const segLen = end - start;
        if (nl >= 0) {
          if (!lineOversized && lineBytes + segLen <= MAX_BOARD_LINE_BYTES) {
            const line =
              lineParts.length === 0
                ? view.toString("utf8", start, end)
                : Buffer.concat([...lineParts, view.subarray(start, end)]).toString("utf8");
            onLine(line);
          }
          lineParts = [];
          lineBytes = 0;
          lineOversized = false;
          start = nl + 1;
        } else {
          if (!lineOversized) {
            if (lineBytes + segLen > MAX_BOARD_LINE_BYTES) {
              lineOversized = true;
              lineParts = [];
            } else if (segLen > 0) {
              lineParts.push(Buffer.from(view.subarray(start, end)));
              lineBytes += segLen;
            }
          }
          start = n;
        }
      }
    }

    if (!lineOversized && lineParts.length > 0) {
      onLine(Buffer.concat(lineParts).toString("utf8"));
    }
  } catch {
    /* ignore unreadable or vanished board file */
  } finally {
    if (fd >= 0) {
      try {
        closeSync(fd);
      } catch {
        /* ignore close errors */
      }
    }
  }
}

function fitSingleMessageToBudget(msg: SwarmMessage, maxBytes: number): SwarmMessage {
  const limit = Math.max(512, maxBytes);
  if (Buffer.byteLength(JSON.stringify(msg)) <= limit) return msg;
  let lo = 0;
  let hi = msg.text.length;
  let best = "";
  while (lo <= hi) {
    const mid = (lo + hi) >>> 1;
    const candidateText = mid < msg.text.length ? `${msg.text.slice(0, mid).trimEnd()}…` : msg.text;
    const size = Buffer.byteLength(JSON.stringify({ ...msg, text: candidateText }));
    if (size <= limit) {
      best = candidateText;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return { ...msg, text: best };
}

export function readAntigravitySwarm(
  thread: string,
  options: { etag?: string; tail?: number; before?: number; nowMs?: number } = {},
): SwarmSnapshot {
  const conversationId = resolveNativeSessionId(thread);
  if (!conversationId) return emptySnapshot("");

  const located = locateSwarm(conversationId);
  if (!located) return emptySnapshot(conversationId);

  const { appData, swarmDir, swarmId, currentMember, roster } = located;
  const membersMap =
    roster.members && typeof roster.members === "object" && !Array.isArray(roster.members)
      ? (roster.members as Record<string, RawMember>)
      : {};
  const memberNames = Object.keys(membersMap);
  const boardFile = join(swarmDir, "board.jsonl");
  const planFile = join(swarmDir, "plan.json");
  const viewFile = join(swarmDir, "view.json");
  const membersFile = join(swarmDir, "members.json");

  const tailLimit = Math.max(1, Math.min(MAX_TAIL, options.tail ?? DEFAULT_TAIL));
  const beforeCursor = options.before;
  const nowMs = options.nowMs ?? Date.now();

  // Build deterministic file fingerprint from metadata + member transcript metadata.
  // Time-dependent alert deadlines are encoded in the ETag suffix (fileHash:expiresMs)
  // so unchanged-file polls still fire stuck and tool-error transitions on schedule.
  const stampParts: string[] = [
    ETAG_VERSION,
    swarmId,
    currentMember,
    String(beforeCursor ?? ""),
    String(tailLimit),
  ];
  for (const file of [membersFile, boardFile, planFile, viewFile]) {
    const s = statOf(file);
    stampParts.push(`${s.mtime}:${s.size}:${s.ino}`);
  }
  for (const name of [...memberNames].sort()) {
    const conv = membersMap[name]?.conversation_id ?? "";
    const trPath = conv
      ? brainPath(appData, conv, ".system_generated", "logs", "transcript.jsonl")
      : null;
    const s = trPath ? statOf(trPath) : { mtime: 0, size: -1, ino: 0 };
    stampParts.push(`${name}:${s.mtime}:${s.size}:${s.ino}`);
  }
  const fileHash = sha256(stampParts.join("|")).slice(0, 24);
  if (beforeCursor === undefined && matchesEtag(options.etag, fileHash, nowMs)) {
    return {
      ...emptySnapshot(conversationId),
      status: "unchanged",
      etag: options.etag ?? fileHash,
      swarm_id: swarmId,
      current_member: currentMember,
    };
  }

  const planObj = withinBrain(appData, planFile, true)
    ? parseJsonObject(readBoundedText(planFile, MAX_JSON_BYTES))
    : null;
  const viewObj = withinBrain(appData, viewFile, true)
    ? parseJsonObject(readBoundedText(viewFile, MAX_VIEW_BYTES))
    : null;

  // Build channel registry & bounded message page by streaming board.jsonl in fixed chunks.
  const channelRegistry = new Map<
    string,
    { name: string; topic: string; archived: boolean; count: number }
  >();
  channelRegistry.set(MAIN_CHANNEL, { name: MAIN_CHANNEL, topic: "", archived: false, count: 0 });

  const postCountByMember = new Map<string, number>();
  const lastPostByMember = new Map<string, MemberPostSummary>();
  const lastDoneByMember = new Map<string, string>();
  const edgeMap = new Map<string, SwarmEdge>();
  let lastTeamPostSeq = 0;
  const monitorState: { post: MonitorStallSummary | null } = { post: null };

  const hasBefore = beforeCursor !== undefined && Number.isFinite(beforeCursor);
  const beforeLimit = hasBefore ? Math.max(0, Math.trunc(beforeCursor)) : Number.POSITIVE_INFINITY;
  const pageWindow: BoardWindowEntry[] = [];
  let pageBytes = 0;
  let totalMessages = 0;
  let headSeq = 0;
  let lastMessageTimeMs = 0;

  if (withinBrain(appData, boardFile, true)) {
    streamBoardLines(boardFile, (line) => {
      if (!line.trim()) return;
      let parsed: unknown;
      try {
        parsed = JSON.parse(line) as unknown;
      } catch {
        return; /* ignore torn final line */
      }
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return;
      const row = parsed as RawBoardRow;

      const idx = totalMessages++;
      const seq = typeof row.seq === "number" ? Math.trunc(row.seq) : idx + 1;
      const agent = typeof row.agent === "string" ? row.agent.slice(0, 128) : "";
      const rawText = typeof row.text === "string" ? row.text : "";
      const time = typeof row.time === "string" ? row.time.slice(0, 128) : "";
      const timeMs = boardTimeMs(time);
      const channel =
        typeof row.channel === "string" && row.channel.trim()
          ? row.channel.trim().slice(0, 128)
          : MAIN_CHANNEL;
      const control =
        row.control && typeof row.control === "object" && !Array.isArray(row.control)
          ? row.control
          : null;

      headSeq = seq;
      lastMessageTimeMs = timeMs;

      if (control) {
        const chName =
          typeof control.channel === "string" ? control.channel.trim().slice(0, 128) : "";
        if (
          control.op === "create" &&
          chName &&
          !channelRegistry.has(chName) &&
          channelRegistry.size < MAX_SNAPSHOT_CHANNELS
        ) {
          channelRegistry.set(chName, {
            name: chName,
            topic: typeof control.topic === "string" ? control.topic.slice(0, 1024) : "",
            archived: false,
            count: 0,
          });
        } else if (
          control.op === "archive" &&
          chName &&
          (channelRegistry.has(chName) || channelRegistry.size < MAX_SNAPSHOT_CHANNELS)
        ) {
          const existing = channelRegistry.get(chName) ?? {
            name: chName,
            topic: "",
            archived: true,
            count: 0,
          };
          existing.archived = true;
          channelRegistry.set(chName, existing);
        }
      }
      const chEntry = channelRegistry.get(channel) ?? {
        name: channel,
        topic: "",
        archived: false,
        count: 0,
      };
      if (!control) chEntry.count++;
      if (channelRegistry.size < MAX_SNAPSHOT_CHANNELS || channelRegistry.has(channel))
        channelRegistry.set(channel, chEntry);

      const { mentions: rawMentions, all } = control
        ? { mentions: [] as string[], all: false }
        : mentionsOf(rawText, memberNames);
      const mentions = rawMentions.filter((m) => m !== agent);
      const isDone =
        !control &&
        DONE_PREFIX_RE.test(rawText.replace(/^((?:@[#A-Za-z0-9_-]+[\s,:–—-]*)+)/, "").trim());

      if (!control && agent) {
        // Stats and task notes are read only for roster members. Unlisted senders
        // can still appear on the board without growing the per-member maps.
        if (Object.hasOwn(membersMap, agent) || agent === "coordinator") {
          const note = cleanNote(rawText);
          postCountByMember.set(agent, (postCountByMember.get(agent) ?? 0) + 1);
          lastPostByMember.set(agent, {
            seq,
            time,
            time_ms: timeMs,
            mentions,
            is_broadcast: all,
            is_done: isDone,
            hasAsk: ASK_RE.test(rawText),
            note,
          });
          if (isDone) lastDoneByMember.set(agent, note);
        }

        const memberMeta = membersMap[agent];
        const sysRole = memberMeta ? isSystemRole(agent, memberMeta) : ROLE_WORKER_RE.test(agent);
        if (sysRole && /^monitor(?:-\d+)?$/.test(agent) && STALL_TAG_RE.test(rawText)) {
          monitorState.post = {
            seq,
            agent,
            title: oneLine(rawText.replace(STALL_TAG_RE, ""), 160),
          };
        } else if (!sysRole) {
          lastTeamPostSeq = seq;
          const targets = new Set<string>(mentions);
          if (all) {
            for (const other of memberNames) {
              if (other !== agent && !isSystemRole(other, membersMap[other] ?? {})) {
                targets.add(other);
              }
            }
          }
          for (const to of targets) {
            if (to === agent) continue;
            const key = `${agent}->${to}`;
            if (!edgeMap.has(key) && edgeMap.size >= MAX_SNAPSHOT_MEMBERS * MAX_SNAPSHOT_MEMBERS)
              continue;
            const edge = edgeMap.get(key) ?? { from: agent, to, count: 0, direct: 0, via_all: 0 };
            edge.count++;
            if (mentions.includes(to)) edge.direct++;
            else edge.via_all++;
            edgeMap.set(key, edge);
          }
        }
      }

      if (idx < beforeLimit) {
        const text =
          rawText.length > MAX_BOARD_MESSAGE_TEXT
            ? `${rawText.slice(0, MAX_BOARD_MESSAGE_TEXT - 1).trimEnd()}…`
            : rawText;
        const msg: SwarmMessage = {
          seq,
          agent,
          text,
          time,
          time_ms: timeMs,
          channel,
          mentions,
          is_broadcast: all,
          is_done: isDone,
          is_control: Boolean(control),
        };
        const jsonBytes = Buffer.byteLength(JSON.stringify(msg)) + 1;
        pageWindow.push({ index: idx, msg, jsonBytes });
        pageBytes += jsonBytes;
        while (
          pageWindow.length > tailLimit ||
          (pageWindow.length > 1 && pageBytes > MAX_BOARD_PAGE_BYTES)
        ) {
          const dropped = pageWindow.shift();
          if (dropped) pageBytes -= dropped.jsonBytes;
        }
      }
    });
  }

  // Plan tasks lookup for task_title on each member.
  const planTasks: Record<string, string> = {};
  if (planObj?.tasks && typeof planObj.tasks === "object" && !Array.isArray(planObj.tasks)) {
    for (const [k, v] of Object.entries(planObj.tasks as Record<string, unknown>)) {
      if (typeof v === "string" && v.trim()) planTasks[k] = v.trim();
    }
  }

  // Determine member summaries and alerts.
  const alerts: SwarmAlert[] = [];
  const memberSummaries = new Map<string, TranscriptSummary | null>();
  for (const name of memberNames) {
    const m = membersMap[name] ?? {};
    const conv = typeof m.conversation_id === "string" ? m.conversation_id : "";
    memberSummaries.set(name, conv ? summarizeTranscript(appData, conv) : null);
  }

  // Detect finished swarm (coordinator posted [done] with no mentions/broadcast, or all workers killed & done).
  const lastCoordPost = lastPostByMember.get("coordinator");
  const coordClosed =
    Boolean(lastCoordPost?.is_done) &&
    lastCoordPost?.mentions.length === 0 &&
    !lastCoordPost?.is_broadcast;

  const nonSystemNames = memberNames.filter((n) => !isSystemRole(n, membersMap[n] ?? {}));
  const workerNames = nonSystemNames.filter((n) => n !== "coordinator");
  const allWorkersKilled =
    workerNames.length > 0 && workerNames.every((n) => Boolean(membersMap[n]?.killed));
  const finished = coordClosed || allWorkersKilled;

  const members: SwarmMember[] = [];
  let activeCount = 0;
  let waitingCount = 0;
  let killedCount = 0;
  let nextDeadlineMs = 0;
  const considerDeadline = (ms: number) => {
    if (ms > nowMs && (nextDeadlineMs === 0 || ms < nextDeadlineMs)) {
      nextDeadlineMs = ms;
    }
  };

  for (const name of memberNames) {
    const m = membersMap[name] ?? {};
    const role = roleOf(name, m);
    const sysRole = isSystemRole(name, m);
    const tr = memberSummaries.get(name) ?? null;
    const killed = Boolean(m.killed);
    const wakeMode = typeof m.wake_mode === "string" ? m.wake_mode : "";
    const lastReadSeq = typeof m.last_read_seq === "number" ? Math.trunc(m.last_read_seq) : 0;
    const unread = Math.max(0, headSeq - lastReadSeq);
    const lastPost = lastPostByMember.get(name);
    const model =
      (typeof m.applied_model === "string" && m.applied_model) ||
      (typeof m.model === "string" && m.model) ||
      (typeof m.desired_model === "string" && m.desired_model) ||
      "";
    const workspaceMode = typeof m.workspace_mode === "string" ? m.workspace_mode : "inherit";

    let baseStatus: "working" | "waiting" | "killed";
    if (killed) baseStatus = "killed";
    else if (tr) baseStatus = tr.idle ? "waiting" : "working";
    else if (wakeMode === "mentions" || wakeMode === "anything") baseStatus = "waiting";
    else baseStatus = "working";

    let issueKind: string | null = null;
    let issueDetail: string | null = null;
    if (!killed && tr && !finished) {
      const ageMs = tr.mtimeMs > 0 ? Math.max(0, nowMs - tr.mtimeMs) : 0;
      const isModelErr = tr.lastType === "ERROR_MESSAGE";
      const isToolErr = tr.lastStatus === "ERROR" && ageMs >= STEP_ERROR_SETTLE_MS;
      if (isModelErr || isToolErr) {
        issueKind = QUOTA_RE.test(tr.lastError) ? "quota" : "error";
        issueDetail = tr.lastError || `${tr.lastType || "step"} failed`;
      } else {
        if (tr.mtimeMs > 0 && tr.lastStatus === "ERROR") {
          considerDeadline(tr.mtimeMs + STEP_ERROR_SETTLE_MS);
        }
        if (baseStatus === "working") {
          if (ageMs >= STUCK_MS) {
            issueKind = "stuck";
            const stuckMins = Math.floor(ageMs / 60000);
            issueDetail = `No progress for ${stuckMins}m`;
            if (tr.mtimeMs > 0) {
              considerDeadline(tr.mtimeMs + (stuckMins + 1) * 60000);
            }
          } else if (tr.mtimeMs > 0) {
            considerDeadline(tr.mtimeMs + STUCK_MS);
          }
        }
      }
    }

    let status: SwarmMember["status"] = baseStatus;
    let waitingOn: string | null = null;
    const parked =
      !killed && baseStatus === "waiting" && (wakeMode === "mentions" || wakeMode === "anything");

    if (!killed && !finished && issueKind) {
      status = name === "coordinator" ? "needs_you" : "issue";
      alerts.push({
        id: `sys-${issueKind}-${name}`,
        kind: issueKind,
        severity: issueKind === "quota" || name === "coordinator" ? "high" : "med",
        title:
          issueKind === "quota"
            ? `@${name} quota limit`
            : issueKind === "stuck"
              ? `@${name} appears stuck`
              : `@${name} stopped on error`,
        detail: issueDetail ?? "",
        member: name,
        seq: lastPost?.seq ?? null,
      });
    } else if (!killed && !finished && name === "coordinator" && tr?.idle && tr.replyAsk) {
      status = "needs_you";
      alerts.unshift({
        id: "sys-coordinator-reply",
        kind: "needs_you",
        severity: "high",
        title: tr.replyAsk,
        detail: "Coordinator is waiting for your reply in chat.",
        member: "coordinator",
        seq: headSeq || null,
      });
    } else if (
      !killed &&
      !finished &&
      baseStatus === "waiting" &&
      !sysRole &&
      lastPost &&
      lastPost.mentions.length > 0 &&
      lastPost.hasAsk
    ) {
      const target = lastPost.mentions[0] ?? null;
      const targetLast = target ? lastPostByMember.get(target) : undefined;
      if (target && (!targetLast || targetLast.seq < lastPost.seq)) {
        status = "waiting_on";
        waitingOn = target;
      }
    }

    if (!sysRole) {
      if (killed) killedCount++;
      else if (status === "working") activeCount++;
      else waitingCount++;
    }

    members.push({
      name,
      conversation_id: typeof m.conversation_id === "string" ? m.conversation_id : "",
      role,
      status,
      waiting_on: waitingOn,
      parked,
      wake_mode: wakeMode,
      model,
      workspace_mode: workspaceMode,
      killed,
      system_role: sysRole,
      task_title: planTasks[name] ?? "",
      steps: tr?.steps ?? 0,
      posts: postCountByMember.get(name) ?? 0,
      unread,
      last_read_seq: lastReadSeq,
      last_post_seq: lastPost?.seq ?? 0,
      last_post_time: lastPost?.time ?? "",
      activity: status === "working" ? (tr?.activity ?? "") : "",
      activity_kind: status === "working" ? (tr?.activityKind ?? "") : "",
      activity_tool: status === "working" ? (tr?.activityTool ?? null) : null,
      issue_kind: issueKind,
      issue_detail: issueDetail,
      updated_ms: Math.max(tr?.mtimeMs ?? 0, lastPost?.time_ms ?? 0),
    });
  }

  // Sort members: active -> waiting/needs/issue -> killed; coordinator first, then alphabetical.
  const memberRank = (m: SwarmMember): number => {
    if (m.killed) return 3;
    if (m.status === "working") return 0;
    if (m.status === "needs_you" || m.status === "issue") return 1;
    return 2;
  };
  members.sort((a, b) => {
    const r = memberRank(a) - memberRank(b);
    if (r !== 0) return r;
    if (a.name === "coordinator") return -1;
    if (b.name === "coordinator") return 1;
    return a.name.localeCompare(b.name);
  });

  // Stall alert from monitor when no non-system member is actively working.
  const lastMonitorPost = monitorState.post;
  if (
    !finished &&
    activeCount === 0 &&
    lastMonitorPost &&
    (lastTeamPostSeq === 0 || lastMonitorPost.seq >= lastTeamPostSeq)
  ) {
    alerts.push({
      id: `sys-stall-${lastMonitorPost.seq}`,
      kind: "stall",
      severity: "med",
      title: lastMonitorPost.title,
      detail: `Reported by @${lastMonitorPost.agent} (#${lastMonitorPost.seq})`,
      member: lastMonitorPost.agent,
      seq: lastMonitorPost.seq,
    });
  }

  // Merge narrator view.json attention items if present.
  if (viewObj && Array.isArray(viewObj.attention)) {
    for (const rawAtt of viewObj.attention.slice(0, 12)) {
      if (!rawAtt || typeof rawAtt !== "object" || Array.isArray(rawAtt)) continue;
      const att = rawAtt as Record<string, unknown>;
      const kind = typeof att.kind === "string" ? att.kind : "fyi";
      const title = typeof att.title === "string" ? oneLine(att.title, 160) : "";
      if (!title) continue;
      const id = typeof att.id === "string" && att.id ? att.id : `view-${alerts.length}`;
      if (alerts.some((a) => a.id === id)) continue;
      const refs = Array.isArray(att.refs) ? att.refs : [];
      let refMember: string | null = null;
      let refSeq: number | null = null;
      for (const r of refs) {
        if (r && typeof r === "object") {
          const rr = r as Record<string, unknown>;
          if (!refMember && typeof rr.member === "string") refMember = rr.member;
          if (refSeq === null && typeof rr.seq === "number") refSeq = Math.trunc(rr.seq);
        }
      }
      alerts.push({
        id,
        kind,
        severity: typeof att.severity === "string" ? att.severity : "med",
        title,
        detail: typeof att.why === "string" ? oneLine(att.why, 200) : "",
        member: refMember,
        seq: refSeq,
      });
    }
  }

  // Build Goal & Phase.
  const goalObj =
    (viewObj?.goal && typeof viewObj.goal === "object" && !Array.isArray(viewObj.goal)
      ? (viewObj.goal as Record<string, unknown>)
      : null) ??
    (planObj?.goal && typeof planObj.goal === "object" && !Array.isArray(planObj.goal)
      ? (planObj.goal as Record<string, unknown>)
      : null);
  const goal: SwarmGoal | null =
    goalObj && typeof goalObj.title === "string" && goalObj.title.trim()
      ? {
          title: oneLine(goalObj.title, 100),
          line: typeof goalObj.line === "string" ? oneLine(goalObj.line, 180) : "",
        }
      : null;

  const headline =
    typeof viewObj?.headline === "string" && viewObj.headline.trim()
      ? oneLine(viewObj.headline, 220)
      : goal?.line || "";

  const phaseRaw =
    viewObj?.phase && typeof viewObj.phase === "object" && !Array.isArray(viewObj.phase)
      ? (viewObj.phase as Record<string, unknown>)
      : null;
  const phase: SwarmPhase | null =
    phaseRaw && typeof phaseRaw.label === "string" && phaseRaw.label.trim()
      ? {
          label: oneLine(phaseRaw.label, 48),
          index: typeof phaseRaw.index === "number" ? Math.max(1, Math.trunc(phaseRaw.index)) : 1,
          total: typeof phaseRaw.total === "number" ? Math.max(1, Math.trunc(phaseRaw.total)) : 1,
        }
      : null;

  // Build Threads & Tasks from view.json, plan.json, or fallback status groups.
  const memberByName = new Map(members.map((m) => [m.name, m]));
  const threads = buildThreads(
    viewObj,
    planObj,
    planTasks,
    members,
    memberByName,
    lastDoneByMember,
    lastPostByMember,
    finished,
  );

  let doneTasks = 0;
  let totalTasks = 0;
  for (const t of threads) {
    doneTasks += t.done_count;
    totalTasks += t.total_count;
  }

  // Bound structural arrays to stay within the Rust bridge limits.
  const boundedMembers =
    members.length > MAX_SNAPSHOT_MEMBERS ? members.slice(0, MAX_SNAPSHOT_MEMBERS) : members;
  const boundedThreads =
    threads.length > MAX_SNAPSHOT_THREADS ? threads.slice(0, MAX_SNAPSHOT_THREADS) : threads;
  const boundedAlerts =
    alerts.length > MAX_SNAPSHOT_ALERTS ? alerts.slice(0, MAX_SNAPSHOT_ALERTS) : alerts;

  const currentMemberObj = memberByName.get(currentMember);
  const unreadAfterSeq = currentMemberObj?.last_read_seq ?? 0;

  const updatedMs = Math.max(
    ...members.map((m) => m.updated_ms),
    lastMessageTimeMs,
    statOf(membersFile).mtime,
    statOf(boardFile).mtime,
    statOf(planFile).mtime,
  );

  const channels: SwarmChannel[] = [...channelRegistry.values()].map((c) => ({
    name: c.name,
    topic: c.topic,
    archived: c.archived,
    message_count: c.count,
  }));

  const rawEdges = [...edgeMap.values()];
  const edges =
    rawEdges.length > MAX_SNAPSHOT_EDGES
      ? rawEdges.sort((a, b) => b.count - a.count).slice(0, MAX_SNAPSHOT_EDGES)
      : rawEdges;

  const title =
    (typeof roster.title === "string" && roster.title.trim()) || goal?.title || "Untitled swarm";
  const etag = nextDeadlineMs > 0 ? `${fileHash}:${Math.trunc(nextDeadlineMs)}` : fileHash;
  const endIndex = hasBefore ? Math.min(totalMessages, beforeLimit) : totalMessages;

  const baseSnapshot: SwarmSnapshot = {
    status: "ready",
    etag,
    swarm_id: swarmId,
    title,
    conversation_id: conversationId,
    current_member: currentMember,
    head_seq: headSeq,
    finished,
    updated_ms: updatedMs,
    goal,
    headline,
    phase,
    counts: {
      active: activeCount,
      waiting: waitingCount,
      killed: killedCount,
      done_tasks: doneTasks,
      total_tasks: totalTasks,
    },
    channels,
    members: boundedMembers,
    threads: boundedThreads,
    alerts: boundedAlerts,
    messages: [],
    messages_offset: endIndex,
    total_messages: totalMessages,
    unread_after_seq: unreadAfterSeq,
    edges,
  };

  // Fit visible message page inside the Rust MAX_SWARM_BYTES wire cap while preserving
  // exact contiguous pagination (messages_offset + messages.length === endIndex).
  const envelopeBytes = Buffer.byteLength(JSON.stringify(baseSnapshot));
  const messageBudget = Math.max(0, MAX_SNAPSHOT_BYTES - envelopeBytes);
  let visibleEntries = pageWindow;
  let trimStart = 0;
  let keptBytes = pageBytes;
  while (visibleEntries.length - trimStart > 1 && keptBytes > messageBudget) {
    const dropped = visibleEntries[trimStart++];
    if (dropped) keptBytes -= dropped.jsonBytes;
  }
  if (trimStart > 0) {
    visibleEntries = visibleEntries.slice(trimStart);
  }
  if (visibleEntries.length === 1 && keptBytes > messageBudget) {
    const only = visibleEntries[0];
    if (only) {
      visibleEntries = [{ ...only, msg: fitSingleMessageToBudget(only.msg, messageBudget) }];
    }
  }
  const visibleMessages = visibleEntries.map((entry) => entry.msg);
  const messagesOffset =
    visibleEntries.length > 0 ? (visibleEntries[0]?.index ?? endIndex) : endIndex;

  return {
    ...baseSnapshot,
    messages: visibleMessages,
    messages_offset: messagesOffset,
  };
}

function buildThreads(
  viewObj: ObjectValue | null,
  planObj: ObjectValue | null,
  planTasks: Record<string, string>,
  members: SwarmMember[],
  memberByName: Map<string, SwarmMember>,
  lastDoneByMember: Map<string, string>,
  lastPostByMember: Map<string, MemberPostSummary>,
  finished: boolean,
): SwarmThread[] {
  const workers = members.filter((m) => !m.system_role && m.name !== "coordinator");

  const workerTaskState = (name: string): SwarmTask["state"] => {
    const m = memberByName.get(name);
    if (!m) return "queued";
    if (finished || lastDoneByMember.has(name) || m.killed) return "done";
    if (m.status === "issue" || m.status === "waiting_on") return "blocked";
    if (m.status === "working") return "running";
    if (m.steps > 0 || m.posts > 0) return "running";
    return "queued";
  };

  const threadStateOf = (tasks: SwarmTask[], threadMembers: string[]): SwarmThread["state"] => {
    if (tasks.length > 0 && tasks.every((t) => t.state === "done")) return "done";
    if (threadMembers.some((n) => memberByName.get(n)?.status === "needs_you")) return "needs";
    if (threadMembers.some((n) => memberByName.get(n)?.status === "issue")) return "stuck";
    if (
      tasks.some((t) => t.state === "blocked") ||
      threadMembers.some((n) => memberByName.get(n)?.status === "waiting_on")
    ) {
      return "waiting";
    }
    if (tasks.some((t) => t.state === "running")) return "running";
    return "queued";
  };

  // 1. Prefer view.json workstreams & threads if valid.
  if (viewObj && Array.isArray(viewObj.workstreams) && viewObj.workstreams.length > 0) {
    const wsMap = new Map<string, SwarmTask>();
    for (const raw of viewObj.workstreams) {
      if (!raw || typeof raw !== "object" || Array.isArray(raw)) continue;
      const w = raw as Record<string, unknown>;
      const id = typeof w.id === "string" && w.id ? w.id : `ws-${wsMap.size}`;
      const title = typeof w.title === "string" ? oneLine(w.title, 120) : id;
      const owners = Array.isArray(w.owners)
        ? w.owners.filter((o): o is string => typeof o === "string" && o.length > 0)
        : [];
      const owner = owners[0] ?? "";
      const rawState = typeof w.state === "string" ? w.state : "queued";
      let state: SwarmTask["state"] =
        rawState === "done"
          ? "done"
          : rawState === "blocked" || rawState === "failed"
            ? "blocked"
            : rawState === "active" || rawState === "review"
              ? "running"
              : "queued";
      const ownerObj = owner ? memberByName.get(owner) : undefined;
      if (state !== "done" && ownerObj?.status === "waiting_on") state = "blocked";
      wsMap.set(id, {
        id,
        title,
        owner,
        state,
        note: typeof w.note === "string" ? cleanNote(w.note) : "",
        live_activity:
          ownerObj?.status === "working" && ownerObj.activity ? ownerObj.activity : null,
      });
    }

    const usedWs = new Set<string>();
    const threads: SwarmThread[] = [];
    if (Array.isArray(viewObj.threads)) {
      for (const rawT of viewObj.threads.slice(0, 24)) {
        if (!rawT || typeof rawT !== "object" || Array.isArray(rawT)) continue;
        const t = rawT as Record<string, unknown>;
        const title = typeof t.title === "string" ? oneLine(t.title, 60) : "";
        if (!title) continue;
        const wsIds = Array.isArray(t.workstreams)
          ? t.workstreams.filter((v): v is string => typeof v === "string")
          : [];
        const tasks: SwarmTask[] = [];
        const threadMembers = new Set<string>();
        for (const wsId of wsIds) {
          const task = wsMap.get(wsId);
          if (!task) continue;
          usedWs.add(wsId);
          tasks.push(task);
          if (task.owner) threadMembers.add(task.owner);
        }
        const memberList = [...threadMembers];
        threads.push({
          id: typeof t.id === "string" && t.id ? t.id : `t-${threads.length}`,
          title,
          goal: typeof t.goal === "string" ? oneLine(t.goal, 140) : "",
          state: threadStateOf(tasks, memberList),
          done_count: tasks.filter((x) => x.state === "done").length,
          total_count: tasks.length,
          members: memberList,
          tasks,
        });
      }
    }
    const leftovers = [...wsMap.values()].filter((w) => !usedWs.has(w.id));
    if (leftovers.length > 0) {
      const memberList = [...new Set(leftovers.map((w) => w.owner).filter(Boolean))];
      threads.push({
        id: "_other",
        title: threads.length ? "Other" : "Tasks",
        goal: "",
        state: threadStateOf(leftovers, memberList),
        done_count: leftovers.filter((x) => x.state === "done").length,
        total_count: leftovers.length,
        members: memberList,
        tasks: leftovers,
      });
    }
    if (threads.length > 0) return threads;
  }

  // 2. Plan threads from plan.json.
  if (planObj && Array.isArray(planObj.threads) && planObj.threads.length > 0) {
    const homed = new Set<string>();
    const threads: SwarmThread[] = [];
    for (const rawT of planObj.threads.slice(0, 24)) {
      if (!rawT || typeof rawT !== "object" || Array.isArray(rawT)) continue;
      const t = rawT as Record<string, unknown>;
      const title = typeof t.title === "string" ? oneLine(t.title, 60) : "";
      if (!title) continue;
      const taskOwners = Array.isArray(t.tasks)
        ? t.tasks.filter((v): v is string => typeof v === "string" && v.length > 0)
        : [];
      const tasks: SwarmTask[] = taskOwners.map((owner) => {
        homed.add(owner);
        const m = memberByName.get(owner);
        const donePost = lastDoneByMember.get(owner);
        const lastPost = lastPostByMember.get(owner);
        return {
          id: `plan-${owner}`,
          title: planTasks[owner] || owner,
          owner,
          state: workerTaskState(owner),
          note: donePost ?? lastPost?.note ?? "",
          live_activity: m?.status === "working" && m.activity ? m.activity : null,
        };
      });
      threads.push({
        id: typeof t.id === "string" && t.id ? t.id : `t-${threads.length}`,
        title,
        goal: typeof t.goal === "string" ? oneLine(t.goal, 140) : "",
        state: threadStateOf(tasks, taskOwners),
        done_count: tasks.filter((x) => x.state === "done").length,
        total_count: tasks.length,
        members: taskOwners,
        tasks,
      });
    }
    const extraWorkers = workers.filter((w) => !homed.has(w.name));
    if (extraWorkers.length > 0) {
      const tasks: SwarmTask[] = extraWorkers.map((w) => {
        const donePost = lastDoneByMember.get(w.name);
        const lastPost = lastPostByMember.get(w.name);
        return {
          id: `extra-${w.name}`,
          title: planTasks[w.name] || w.name,
          owner: w.name,
          state: workerTaskState(w.name),
          note: donePost ?? lastPost?.note ?? "",
          live_activity: w.status === "working" && w.activity ? w.activity : null,
        };
      });
      const names = extraWorkers.map((w) => w.name);
      threads.push({
        id: "_other",
        title: "Other",
        goal: "",
        state: threadStateOf(tasks, names),
        done_count: tasks.filter((x) => x.state === "done").length,
        total_count: tasks.length,
        members: names,
        tasks,
      });
    }
    if (threads.length > 0) return threads;
  }

  // 3. Fallback: group workers by state (Working / Waiting / Resting / Done), mirroring hive.js.
  const groups: Array<{
    id: string;
    title: string;
    pick: (m: SwarmMember) => boolean;
  }> = [
    { id: "_working", title: "Working", pick: (m) => m.status === "working" },
    {
      id: "_waiting",
      title: "Waiting",
      pick: (m) => m.status === "waiting_on" || m.status === "issue",
    },
    {
      id: "_resting",
      title: "Resting",
      pick: (m) => m.status === "waiting" && !lastDoneByMember.has(m.name) && !finished,
    },
    {
      id: "_done",
      title: "Done",
      pick: (m) => m.killed || finished || (m.status === "waiting" && lastDoneByMember.has(m.name)),
    },
  ];
  const assigned = new Set<string>();
  const threads: SwarmThread[] = [];
  for (const g of groups) {
    const groupWorkers = workers.filter((w) => !assigned.has(w.name) && g.pick(w));
    if (!groupWorkers.length) continue;
    for (const w of groupWorkers) assigned.add(w.name);
    const tasks: SwarmTask[] = groupWorkers.map((w) => {
      const donePost = lastDoneByMember.get(w.name);
      const lastPost = lastPostByMember.get(w.name);
      return {
        id: `worker-${w.name}`,
        title: planTasks[w.name] || w.name,
        owner: w.name,
        state: g.id === "_done" ? "done" : workerTaskState(w.name),
        note: donePost ?? lastPost?.note ?? "",
        live_activity: w.status === "working" && w.activity ? w.activity : null,
      };
    });
    const names = groupWorkers.map((w) => w.name);
    threads.push({
      id: g.id,
      title: g.title,
      goal: "",
      state: threadStateOf(tasks, names),
      done_count: tasks.filter((x) => x.state === "done").length,
      total_count: tasks.length,
      members: names,
      tasks,
    });
  }
  return threads;
}

function cleanUserTranscriptInput(raw: string): string {
  const userReq = /<USER_REQUEST>\s*([\s\S]*?)\s*<\/USER_REQUEST>/.exec(raw);
  if (userReq?.[1]) return userReq[1].trim();
  // Swarm worker initial brief often arrives inside plain text or with <swarm_worker> wrapper.
  const withoutWrapper = raw.replace(/<swarm_worker>[\s\S]*?<\/swarm_worker>/g, "").trim();
  return withoutWrapper || raw.trim();
}

function formatToolArgs(args: unknown): string {
  if (!args || typeof args !== "object" || Array.isArray(args)) return "";
  const cleaned: Record<string, string> = {};
  for (const [key, value] of Object.entries(args as Record<string, unknown>)) {
    cleaned[key] = unquote(value);
  }
  try {
    return JSON.stringify(cleaned);
  } catch {
    return "";
  }
}

export function readAntigravitySwarmMemberTranscript(
  thread: string,
  memberName: string,
): SwarmMemberTranscript {
  check(MEMBER_NAME_RE.test(memberName), "invalid swarm member name");
  const conversationId = resolveNativeSessionId(thread);
  check(conversationId, "Antigravity conversation unavailable");
  const located = locateSwarm(conversationId);
  check(located, "swarm unavailable for this conversation");

  const membersMap =
    located.roster.members &&
    typeof located.roster.members === "object" &&
    !Array.isArray(located.roster.members)
      ? (located.roster.members as Record<string, RawMember>)
      : {};
  const member = membersMap[memberName];
  check(member, "swarm member not found in this conversation's swarm");
  const memberConv = typeof member.conversation_id === "string" ? member.conversation_id : "";
  check(isValidConversationId(memberConv), "swarm member conversation unavailable");

  const trPath = brainPath(
    located.appData,
    memberConv,
    ".system_generated",
    "logs",
    "transcript.jsonl",
  );
  check(
    trPath && withinBrain(located.appData, trPath, true),
    "swarm member transcript unavailable",
  );
  const tail = readBoundedTail(trPath, MEMBER_TRANSCRIPT_BYTES);
  if (!tail) {
    return { member: memberName, conversation_id: memberConv, items: [], has_older: false };
  }

  const steps: Record<string, unknown>[] = [];
  for (const line of tail.text.split("\n")) {
    if (!line.trim()) continue;
    try {
      const parsed = JSON.parse(line) as unknown;
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        steps.push(parsed as Record<string, unknown>);
      }
    } catch {
      /* ignore partial line */
    }
  }

  const items: SwarmMemberTranscriptItem[] = [];
  let pendingTools: SwarmMemberTranscriptItem[] = [];
  let plannerStepIndex = Number.NaN;
  let genericCount = 0;

  for (let idx = 0; idx < steps.length; idx++) {
    const step = steps[idx];
    if (!step) continue;
    const stepIdx = typeof step.step_index === "number" ? Math.trunc(step.step_index) : idx;
    const type = String(step.type ?? "");
    const content = typeof step.content === "string" ? step.content : "";

    if (type === "USER_INPUT") {
      pendingTools = [];
      const text = cleanUserTranscriptInput(content);
      if (text) {
        items.push({
          id: `step-${stepIdx}-user`,
          role: "user",
          text: text.slice(0, 16_000),
          intermediate: false,
        });
      }
    } else if (type === "PLANNER_RESPONSE") {
      pendingTools = [];
      plannerStepIndex = stepIdx;
      genericCount = 0;
      const calls = Array.isArray(step.tool_calls)
        ? (step.tool_calls.filter((v) => v && typeof v === "object") as Record<string, unknown>[])
        : [];
      const replyText = content.trim();
      if (replyText) {
        items.push({
          id: `step-${stepIdx}-assistant`,
          role: "assistant",
          text: replyText.slice(0, 32_000),
          intermediate: calls.length > 0,
        });
      }
      for (let c = 0; c < calls.length; c++) {
        const call = calls[c] ?? {};
        const name = typeof call.name === "string" && call.name ? call.name : "tool";
        const toolItem: SwarmMemberTranscriptItem = {
          id: `step-${stepIdx}-tool-${c}`,
          role: "tool",
          text: "",
          intermediate: true,
          tool: {
            name,
            arguments: formatToolArgs(call.args).slice(0, 4096),
            output: "",
            complete: false,
            failed: false,
          },
        };
        items.push(toolItem);
        pendingTools.push(toolItem);
      }
    } else if (type === "GENERIC" && pendingTools.length > 0) {
      const byIndex = Number.isInteger(step.step_index) && Number.isInteger(plannerStepIndex);
      const targetIdx = byIndex ? stepIdx - plannerStepIndex - 1 : genericCount;
      genericCount++;
      const target = pendingTools[targetIdx];
      if (target?.tool) {
        const status = String(step.status ?? "");
        target.tool.output = content.slice(0, 8192);
        target.tool.complete = status !== "RUNNING";
        target.tool.failed = status === "ERROR";
      }
    } else if (type === "ERROR_MESSAGE") {
      const errText =
        (typeof step.error === "string" && step.error) || content || "Model execution error";
      items.push({
        id: `step-${stepIdx}-error`,
        role: "error",
        text: errText.slice(0, 4096),
        intermediate: false,
      });
    }
  }

  const trimmed = items.length > MAX_MEMBER_ITEMS ? items.slice(-MAX_MEMBER_ITEMS) : items;
  return {
    member: memberName,
    conversation_id: memberConv,
    items: trimmed,
    has_older: tail.truncated || items.length > MAX_MEMBER_ITEMS,
  };
}

export function swarmSnapshotJson(
  thread: string,
  options: { etag?: string; tail?: number; before?: number } = {},
): Json {
  return readAntigravitySwarm(thread, options) as unknown as Json;
}

export function swarmMemberTranscriptJson(thread: string, memberName: string): Json {
  return readAntigravitySwarmMemberTranscript(thread, memberName) as unknown as Json;
}
