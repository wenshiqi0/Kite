import { type Json, type ObjectValue, optionalString, parse } from "@kite/protocol";
import { optionalObject } from "@kite/runtime/socket";

export const INLINE_TOOL_BYTES = 768;
export const PREVIEW_MAX_BYTES = 1024;
const MAX_ARRAY_ITEMS = 8;
const MAX_EXEC_CALLS = 16;

export interface AcpToolLocation extends ObjectValue {
  path: string;
  line?: number;
}

export interface AcpToolMetadata {
  name: string;
  title?: string;
  kind?: string;
  locations?: AcpToolLocation[];
  arguments: string;
}

export function firstLinePreview(value: string, maxChars = 120): string {
  const lines = value.trimStart().slice(0, 600).split(/\r?\n/);
  const line = lines.find((entry) => entry.trim().length > 0) ?? lines[0] ?? "";
  return Array.from(line.trim()).slice(0, maxChars).join("");
}

export function truncateUtf8(text: string, maxBytes: number): { text: string; truncated: boolean } {
  if (Buffer.byteLength(text, "utf8") <= maxBytes) return { text, truncated: false };
  if (maxBytes <= 0) return { text: "", truncated: text.length > 0 };
  const buf = Buffer.from(text, "utf8");
  let end = maxBytes;
  // Walk back past UTF-8 continuation bytes (10xxxxxx) so we never split a code point.
  while (end > 0 && ((buf[end] ?? 0) & 0xc0) === 0x80) end--;
  return { text: buf.subarray(0, end).toString("utf8"), truncated: true };
}

export function extractLeadingComment(code: string): string | undefined {
  let remaining = code.trimStart();
  while (/^\/\/\s*@exec:[^\r\n]*/.test(remaining)) {
    remaining = remaining.replace(/^\/\/\s*@exec:[^\r\n]*(?:\r?\n|$)/, "").trimStart();
  }
  if (remaining.startsWith("//")) {
    const line = remaining.slice(2).split(/\r?\n/)[0]?.trim() ?? "";
    return line ? firstLinePreview(line, 120) : undefined;
  }
  if (remaining.startsWith("/*")) {
    const close = remaining.indexOf("*/", 2);
    const body = close >= 0 ? remaining.slice(2, close) : remaining.slice(2, 300);
    const line =
      body
        .split(/\r?\n/)
        .map((entry) => entry.replace(/^\s*\*\s?/, "").trim())
        .find((entry) => entry.length > 0) ?? "";
    return line ? firstLinePreview(line, 120) : undefined;
  }
  if (remaining.startsWith("#") && !remaining.startsWith("#!")) {
    const line = remaining.slice(1).split(/\r?\n/)[0]?.trim() ?? "";
    return line ? firstLinePreview(line, 120) : undefined;
  }
  return undefined;
}

export interface PatchFileSummary extends ObjectValue {
  path: string;
  kind: "add" | "update" | "delete" | "move";
  added: number;
  removed: number;
}

export function extractPatchSummary(
  text: string,
): { files: PatchFileSummary[]; total?: number } | undefined {
  if (!text.includes("*** ")) return undefined;
  const files: PatchFileSummary[] = [];
  let current: PatchFileSummary | undefined;
  for (const rawLine of text.split(/\r?\n/)) {
    const addMatch = /^\*\*\* Add File:\s*(.+)$/.exec(rawLine);
    if (addMatch?.[1]) {
      current = { path: addMatch[1].trim(), kind: "add", added: 0, removed: 0 };
      files.push(current);
      continue;
    }
    const updateMatch = /^\*\*\* Update File:\s*(.+)$/.exec(rawLine);
    if (updateMatch?.[1]) {
      current = { path: updateMatch[1].trim(), kind: "update", added: 0, removed: 0 };
      files.push(current);
      continue;
    }
    const deleteMatch = /^\*\*\* Delete File:\s*(.+)$/.exec(rawLine);
    if (deleteMatch?.[1]) {
      current = { path: deleteMatch[1].trim(), kind: "delete", added: 0, removed: 0 };
      files.push(current);
      continue;
    }
    const moveMatch = /^\*\*\* Move to:\s*(.+)$/.exec(rawLine);
    if (moveMatch?.[1] && current) {
      current.kind = "move";
      current.path = moveMatch[1].trim();
      continue;
    }
    if (!current || rawLine.startsWith("*** ") || rawLine.startsWith("@@")) continue;
    if (rawLine.startsWith("+") && !rawLine.startsWith("+++")) current.added++;
    else if (rawLine.startsWith("-") && !rawLine.startsWith("---")) current.removed++;
  }
  if (!files.length) return undefined;
  const capped = files.slice(0, MAX_ARRAY_ITEMS).map((entry) => ({
    ...entry,
    path: firstLinePreview(entry.path, 120),
  }));
  return files.length > MAX_ARRAY_ITEMS
    ? { files: capped, total: files.length }
    : { files: capped };
}

function countDiffLines(diff: string): { added: number; removed: number } {
  let added = 0;
  let removed = 0;
  for (const line of diff.split(/\r?\n/)) {
    if (line.startsWith("+") && !line.startsWith("+++")) added++;
    else if (line.startsWith("-") && !line.startsWith("---")) removed++;
  }
  return { added, removed };
}

function extractChangesSummary(value: unknown): ObjectValue[] | undefined {
  if (!Array.isArray(value) || value.length === 0) return undefined;
  const out: ObjectValue[] = [];
  for (const entry of value.slice(0, MAX_ARRAY_ITEMS)) {
    const row = optionalObject(entry);
    const path = optionalString(row.path || row.file_path || row.filePath).trim();
    if (!path) continue;
    const rawKind = row.kind;
    const kind =
      typeof rawKind === "string"
        ? rawKind
        : rawKind && typeof rawKind === "object" && !Array.isArray(rawKind)
          ? optionalString(optionalObject(rawKind).type)
          : "";
    const diff = optionalString(row.diff);
    const counts = diff ? countDiffLines(diff) : undefined;
    out.push({
      path: firstLinePreview(path, 120),
      ...(kind ? { kind: firstLinePreview(kind, 24) } : {}),
      ...(counts ? { added: counts.added, removed: counts.removed } : {}),
    });
  }
  return out.length ? out : undefined;
}

function extractCommandActionsSummary(value: unknown): Json[] | undefined {
  if (!Array.isArray(value) || value.length === 0) return undefined;
  const out: Json[] = [];
  for (const entry of value.slice(0, MAX_ARRAY_ITEMS)) {
    if (typeof entry === "string") {
      const cleaned = firstLinePreview(entry, 120);
      if (cleaned) out.push(cleaned);
      continue;
    }
    if (entry && typeof entry === "object" && !Array.isArray(entry)) {
      const row = optionalObject(entry);
      const compact: ObjectValue = {};
      for (const key of ["type", "kind", "command", "path", "name", "query", "pattern"]) {
        const val = optionalString(row[key]);
        if (val) compact[key] = firstLinePreview(val, 100);
      }
      if (Object.keys(compact).length > 0) out.push(compact);
    }
  }
  return out.length ? out : undefined;
}

function extractActivePlanItem(items: unknown, field: "todos" | "plan"): ObjectValue[] | undefined {
  if (!Array.isArray(items) || items.length === 0) return undefined;
  const rows = items
    .filter((entry) => entry && typeof entry === "object" && !Array.isArray(entry))
    .map(optionalObject);
  if (!rows.length) return undefined;
  const statusOf = (row: ObjectValue) => optionalString(row.status).toLowerCase();
  const chosen =
    rows.find((row) => {
      const s = statusOf(row);
      return s === "in_progress" || s === "inprogress";
    }) ??
    rows.find((row) => {
      const s = statusOf(row);
      return s === "pending" || s === "todo";
    }) ??
    rows[0];
  if (!chosen) return undefined;
  if (field === "todos") {
    const content = firstLinePreview(optionalString(chosen.content), 120);
    const activeForm = firstLinePreview(optionalString(chosen.activeForm), 120);
    const status = firstLinePreview(optionalString(chosen.status) || "pending", 24);
    if (!content && !activeForm) return undefined;
    return [
      {
        ...(content ? { content } : {}),
        ...(activeForm ? { activeForm } : {}),
        status,
      },
    ];
  }
  const step = firstLinePreview(optionalString(chosen.step || chosen.content), 120);
  const status = firstLinePreview(optionalString(chosen.status) || "pending", 24);
  if (!step) return undefined;
  return [{ step, status }];
}

function readJsStringLiteral(source: string, start: number): { value: string; end: number } | null {
  const quote = source[start];
  if (quote !== '"' && quote !== "'" && quote !== "`") return null;
  let value = "";
  let i = start + 1;
  while (i < source.length) {
    const ch = source[i];
    if (quote === "`" && ch === "$" && source[i + 1] === "{") {
      // Template literal head before interpolation: skip to matching closing backtick.
      const head = value;
      let depth = 1;
      i += 2;
      while (i < source.length && depth > 0) {
        const c = source[i];
        if (c === '"' || c === "'" || c === "`") {
          const nested = readJsStringLiteral(source, i);
          i = nested ? nested.end : i + 1;
          continue;
        }
        if (c === "{") depth++;
        else if (c === "}") depth--;
        i++;
      }
      // Continue skipping rest of template literal until unescaped backtick.
      while (i < source.length) {
        if (source[i] === "\\") {
          i += 2;
          continue;
        }
        if (source[i] === "`") return { value: head, end: i + 1 };
        if (source[i] === "$" && source[i + 1] === "{") {
          let inner = 1;
          i += 2;
          while (i < source.length && inner > 0) {
            if (source[i] === "{") inner++;
            else if (source[i] === "}") inner--;
            i++;
          }
          continue;
        }
        i++;
      }
      return { value: head, end: i };
    }
    if (ch === "\\") {
      const next = source[i + 1] ?? "";
      if (next === "n") value += "\n";
      else if (next === "r") value += "\r";
      else if (next === "t") value += "\t";
      else value += next;
      i += 2;
      continue;
    }
    if (ch === quote) return { value, end: i + 1 };
    value += ch;
    i++;
  }
  return { value, end: i };
}

const EXEC_ARG_PRIORITY_KEYS = [
  "cmd",
  "command",
  "CommandLine",
  "file_path",
  "path",
  "Path",
  "TargetFile",
  "pattern",
  "query",
  "Query",
  "url",
  "title",
  "description",
  "label",
  "action",
  "input",
];

function extractFirstStringArg(argSlice: string): string | undefined {
  // Prefer well-known target/command keys inside an object literal argument.
  const keyValues = new Map<string, string>();
  let fallback: string | undefined;
  let i = 0;
  let pendingKey: string | undefined;
  while (i < argSlice.length) {
    const ch = argSlice[i];
    if (ch === "/" && argSlice[i + 1] === "/") {
      const nl = argSlice.indexOf("\n", i + 2);
      i = nl >= 0 ? nl + 1 : argSlice.length;
      continue;
    }
    if (ch === "/" && argSlice[i + 1] === "*") {
      const end = argSlice.indexOf("*/", i + 2);
      i = end >= 0 ? end + 2 : argSlice.length;
      continue;
    }
    if (ch === '"' || ch === "'" || ch === "`") {
      const lit = readJsStringLiteral(argSlice, i);
      if (!lit) {
        i++;
        continue;
      }
      // Check if this string literal is an object key (followed by ':').
      let look = lit.end;
      while (look < argSlice.length && /\s/.test(argSlice[look] ?? "")) look++;
      if (argSlice[look] === ":") {
        pendingKey = lit.value;
        i = look + 1;
        continue;
      }
      const cleaned = firstLinePreview(lit.value, 120);
      if (cleaned) {
        if (pendingKey && !keyValues.has(pendingKey)) keyValues.set(pendingKey, cleaned);
        if (!fallback) fallback = cleaned;
      }
      pendingKey = undefined;
      i = lit.end;
      continue;
    }
    if (/[A-Za-z_$]/.test(ch ?? "")) {
      let end = i + 1;
      while (end < argSlice.length && /[A-Za-z0-9_$]/.test(argSlice[end] ?? "")) end++;
      const ident = argSlice.slice(i, end);
      let look = end;
      while (look < argSlice.length && /\s/.test(argSlice[look] ?? "")) look++;
      if (argSlice[look] === ":") {
        pendingKey = ident;
        i = look + 1;
        continue;
      }
      if (pendingKey && ident !== "await") pendingKey = undefined;
      i = end;
      continue;
    }
    if (ch === "," || ch === "}") pendingKey = undefined;
    i++;
  }
  for (const key of EXEC_ARG_PRIORITY_KEYS) {
    const val = keyValues.get(key);
    if (val) return val;
  }
  return fallback;
}

export interface ExecCallPreview extends ObjectValue {
  tool: string;
  firstStringArg?: string;
}

export function extractExecCalls(code: string): ExecCallPreview[] {
  const calls: ExecCallPreview[] = [];
  let i = 0;
  const len = code.length;
  while (i < len && calls.length < MAX_EXEC_CALLS) {
    const ch = code[i];
    if (ch === "/" && code[i + 1] === "/") {
      const nl = code.indexOf("\n", i + 2);
      i = nl >= 0 ? nl + 1 : len;
      continue;
    }
    if (ch === "/" && code[i + 1] === "*") {
      const end = code.indexOf("*/", i + 2);
      i = end >= 0 ? end + 2 : len;
      continue;
    }
    if (ch === '"' || ch === "'" || ch === "`") {
      const lit = readJsStringLiteral(code, i);
      i = lit ? lit.end : i + 1;
      continue;
    }
    if (
      ch === "t" &&
      code.startsWith("tools.", i) &&
      (i === 0 || !/[A-Za-z0-9_$]/.test(code[i - 1] ?? ""))
    ) {
      let nameEnd = i + 6;
      while (nameEnd < len && /[A-Za-z0-9_$]/.test(code[nameEnd] ?? "")) nameEnd++;
      const tool = code.slice(i + 6, nameEnd);
      let open = nameEnd;
      while (open < len && /\s/.test(code[open] ?? "")) open++;
      if (tool && code[open] === "(") {
        let depth = 1;
        let scan = open + 1;
        const limit = Math.min(len, open + 4096);
        while (scan < limit && depth > 0) {
          const c = code[scan];
          if (c === "/" && code[scan + 1] === "/") {
            const nl = code.indexOf("\n", scan + 2);
            scan = nl >= 0 ? nl + 1 : limit;
            continue;
          }
          if (c === "/" && code[scan + 1] === "*") {
            const end = code.indexOf("*/", scan + 2);
            scan = end >= 0 ? end + 2 : limit;
            continue;
          }
          if (c === '"' || c === "'" || c === "`") {
            const lit = readJsStringLiteral(code, scan);
            scan = lit ? lit.end : scan + 1;
            continue;
          }
          if (c === "(") depth++;
          else if (c === ")") depth--;
          scan++;
        }
        const argSlice = code.slice(open + 1, depth === 0 ? scan - 1 : scan);
        let firstStringArg = extractFirstStringArg(argSlice);
        if (!firstStringArg && tool === "apply_patch") {
          const patch = extractPatchSummary(argSlice);
          if (patch?.files[0]?.path) firstStringArg = patch.files[0].path;
        }
        calls.push({
          tool: firstLinePreview(tool, 64),
          ...(firstStringArg ? { firstStringArg } : {}),
        });
        i = open + 1;
        continue;
      }
    }
    i++;
  }
  return calls;
}

function stringListPreview(
  value: unknown,
  maxItems = MAX_ARRAY_ITEMS,
  maxChars = 120,
): string[] | undefined {
  if (!Array.isArray(value) || value.length === 0) return undefined;
  const items: string[] = [];
  for (const entry of value) {
    if (typeof entry === "string") {
      const cleaned = firstLinePreview(entry, maxChars);
      if (cleaned) items.push(cleaned);
    } else if (entry && typeof entry === "object" && !Array.isArray(entry)) {
      const row = optionalObject(entry);
      const text = optionalString(
        row.sessionId || row.session_id || row.label || row.path || row.id,
      );
      const cleaned = text ? firstLinePreview(text, maxChars) : "";
      if (cleaned) items.push(cleaned);
    }
    if (items.length >= maxItems) break;
  }
  return items.length ? items : undefined;
}

function fitPreviewToBudget(preview: ObjectValue, maxBytes = PREVIEW_MAX_BYTES): ObjectValue {
  const result: ObjectValue = { ...preview };
  const fits = () => Buffer.byteLength(JSON.stringify(result), "utf8") <= maxBytes;
  if (fits()) return result;

  // 1. Shrink array entries first so high-signal keys stay intact.
  const arrayKeys = [
    "_kite_exec_calls",
    "changes",
    "commandActions",
    "paths",
    "files",
    "session_ids",
    "sessions",
    "targets",
  ] as const;
  for (const key of arrayKeys) {
    const arr = result[key];
    if (!Array.isArray(arr)) continue;
    const copy = [...arr];
    while (copy.length > 1 && !fits()) {
      copy.pop();
      result[key] = copy;
    }
    if (fits()) return result;
  }
  if (
    result._kite_patch &&
    typeof result._kite_patch === "object" &&
    !Array.isArray(result._kite_patch)
  ) {
    const patch = optionalObject(result._kite_patch);
    if (Array.isArray(patch.files)) {
      const copy = [...patch.files];
      while (copy.length > 1 && !fits()) {
        copy.pop();
        result._kite_patch = { ...patch, files: copy };
      }
      if (fits()) return result;
    }
  }

  // 2. Shorten string fields progressively.
  for (const limit of [80, 48, 28]) {
    for (const [key, val] of Object.entries(result)) {
      if (typeof val === "string" && val.length > limit) {
        result[key] = Array.from(val).slice(0, limit).join("");
      }
    }
    if (Array.isArray(result._kite_exec_calls)) {
      result._kite_exec_calls = result._kite_exec_calls.map((entry) => {
        const row = optionalObject(entry);
        const arg = optionalString(row.firstStringArg);
        return arg && arg.length > limit
          ? { ...row, firstStringArg: Array.from(arg).slice(0, limit).join("") }
          : row;
      });
    }
    if (fits()) return result;
  }

  // 3. Drop lowest-priority keys if still over budget.
  const dropOrder = [
    "text",
    "cwd",
    "workdir",
    "commandActions",
    "targets",
    "sessions",
    "session_ids",
    "files",
    "paths",
    "_kite_exec_calls",
    "changes",
    "_kite_patch",
    "todos",
    "plan",
    "comment",
    "url",
    "Url",
    "uri",
    "query",
    "Query",
    "pattern",
    "command",
    "cmd",
    "CommandLine",
    "file_path",
    "path",
    "Path",
    "TargetFile",
    "AbsolutePath",
    "description",
    "title",
    "toolSummary",
    "tool_summary",
    "toolAction",
  ];
  for (const key of dropOrder) {
    if (fits()) break;
    if (key in result) delete result[key];
  }
  return result;
}

/**
 * Compute a bounded (<= 1 KiB UTF-8) semantic preview of oversized tool arguments
 * so Rust can derive rich tool activity without inline raw blobs.
 */
export function previewArguments(original: string, name: string): ObjectValue {
  let args: ObjectValue = {};
  try {
    args = optionalObject(parse(original));
  } catch {
    // Custom tool calls (e.g. exec, apply_patch) can carry literal text instead of JSON.
  }
  const preview: ObjectValue = {};

  // Intent, metadata, correlation IDs, working dirs, paths, search/web targets.
  const scalarFields: Array<[string, number]> = [
    ["ToolName", 80],
    ["toolSummary", 120],
    ["tool_summary", 120],
    ["toolAction", 120],
    ["description", 120],
    ["title", 120],
    ["subagent_type", 64],
    ["label", 80],
    ["action", 64],
    ["CommandId", 96],
    ["command_id", 96],
    ["task_id", 96],
    ["cwd", 120],
    ["workdir", 120],
    ["file_path", 140],
    ["path", 140],
    ["Path", 140],
    ["TargetFile", 140],
    ["AbsolutePath", 140],
    ["directory", 120],
    ["dir", 120],
    ["SearchDirectory", 120],
    ["DirectoryPath", 120],
    ["pattern", 120],
    ["query", 120],
    ["Query", 120],
    ["url", 140],
    ["Url", 140],
    ["uri", 140],
    ["command", 200],
    ["cmd", 200],
    ["CommandLine", 200],
  ];
  for (const [field, maxChars] of scalarFields) {
    const val = optionalString(args[field]);
    if (val) preview[field] = firstLinePreview(val, maxChars);
  }

  // Correlation IDs can be numbers or strings (e.g. Codex write_stdin session_id).
  if (typeof args.session_id === "number" && Number.isFinite(args.session_id)) {
    preview.session_id = args.session_id;
  } else if (typeof args.session_id === "string" && args.session_id.trim()) {
    preview.session_id = firstLinePreview(args.session_id, 96);
  }
  if (typeof args.chars === "string") {
    // Preserve empty vs non-empty distinction for write_stdin polling vs input
    // (including whitespace-only or newline-only input such as "\n".repeat(800)).
    if (args.chars.length === 0) {
      preview.chars = "";
    } else {
      const line = firstLinePreview(args.chars, 16);
      preview.chars = line.length > 0 ? line : args.chars.slice(0, 16);
    }
  }

  // Array targets: paths, files, wait/poll session targets, Codex commandActions & changes.
  for (const listKey of ["paths", "files", "session_ids", "sessions", "targets"] as const) {
    const list = stringListPreview(args[listKey]);
    if (list) preview[listKey] = list;
  }
  const commandActions = extractCommandActionsSummary(args.commandActions);
  if (commandActions) preview.commandActions = commandActions;
  const changes = extractChangesSummary(args.changes);
  if (changes) preview.changes = changes;

  // TodoWrite / update_plan active item.
  const todos = extractActivePlanItem(args.todos, "todos");
  if (todos) preview.todos = todos;
  const plan = extractActivePlanItem(args.plan, "plan");
  if (plan) preview.plan = plan;

  // apply_patch raw patch text (either in original literal or args.patch / args.input).
  const patchSource =
    optionalString(args.patch) ||
    optionalString(args.input) ||
    (original.includes("*** ") ? original : "");
  if (patchSource) {
    const patchSummary = extractPatchSummary(patchSource);
    if (patchSummary) preview._kite_patch = patchSummary;
  }

  // JS code mode (exec / functions.exec): leading comment + full-script tools.* calls.
  if (name === "exec" || name === "functions.exec") {
    const code = optionalString(args.code) || optionalString(args.text) || original;
    const comment = extractLeadingComment(code);
    if (comment) preview.comment = comment;
    const leading = code.trimStart().replace(/^\/\/\s*@exec:[^\r\n]*[\r\n]+/, "");
    const line1 = firstLinePreview(leading, 120);
    if (line1) preview.text = line1;
    const calls = extractExecCalls(code);
    if (calls.length > 0) preview._kite_exec_calls = calls;
  }

  return fitPreviewToBudget(preview, PREVIEW_MAX_BYTES);
}

/**
 * Keep wait/poll correlation IDs (session_id / CommandId / task_id) visible
 * when large tool outputs (>768 B) are deferred to attachment files.
 */
export function extractOutputAnchor(output: string): string {
  const anchors: string[] = [];
  let bytes = 0;
  for (const line of output.split(/\r?\n/)) {
    if (
      /(?:session[\s_-]?id|CommandId|command_id|task[\s_-]?id|Process running with session ID)/i.test(
        line,
      )
    ) {
      const cleaned = firstLinePreview(line, 120);
      if (!cleaned) continue;
      const lineBytes = Buffer.byteLength(cleaned, "utf8") + (anchors.length ? 1 : 0);
      if (bytes + lineBytes > 192) break;
      anchors.push(cleaned);
      bytes += lineBytes;
      if (anchors.length >= 2) break;
    }
  }
  return anchors.join("\n");
}

function normalizeAcpTitle(value: Json | undefined): string | undefined {
  const raw = optionalString(value).trim();
  if (!raw) return undefined;
  const first =
    raw
      .split(/\r?\n/)
      .map((line) => line.trim())
      .find(Boolean) ?? "";
  if (!first) return undefined;
  const chars = Array.from(first);
  return chars.length > 160 ? `${chars.slice(0, 159).join("")}…` : first;
}

function looksLikeRawToolId(value: string): boolean {
  return /^[A-Za-z0-9_.:/-]+$/.test(value) || /^Run\s+[A-Za-z0-9_.:-]+$/.test(value);
}

export function normalizeAcpLocations(value: Json | undefined): AcpToolLocation[] | undefined {
  if (!Array.isArray(value) || value.length === 0) return undefined;
  const out: AcpToolLocation[] = [];
  for (const entry of value.slice(0, 16)) {
    if (typeof entry === "string") {
      const path = entry.trim();
      if (path) out.push({ path });
      continue;
    }
    if (entry && typeof entry === "object" && !Array.isArray(entry)) {
      const row = optionalObject(entry);
      const path = optionalString(row.path || row.uri || row.filePath).trim();
      if (!path) continue;
      const line =
        typeof row.line === "number" && Number.isSafeInteger(row.line) && row.line > 0
          ? row.line
          : undefined;
      out.push(line !== undefined ? { path, line } : { path });
    }
  }
  return out.length ? out : undefined;
}

export function extractAcpToolMetadata(tool: ObjectValue): AcpToolMetadata {
  const meta = optionalObject(tool._meta);
  const claudeMeta = optionalObject(meta.claudeCode);
  const rawInputObj =
    tool.rawInput && typeof tool.rawInput === "object" && !Array.isArray(tool.rawInput)
      ? optionalObject(tool.rawInput)
      : {};
  const title = normalizeAcpTitle(tool.title);
  const kind = optionalString(tool.kind).trim() || undefined;
  const locations = normalizeAcpLocations(tool.locations);
  const rawId =
    optionalString(tool.toolName).trim() ||
    optionalString(tool.name).trim() ||
    optionalString(meta.toolName).trim() ||
    optionalString(claudeMeta.toolName).trim() ||
    optionalString(rawInputObj.ToolName).trim() ||
    optionalString(rawInputObj.toolName).trim() ||
    undefined;
  const name = rawId || (title && looksLikeRawToolId(title) ? title : kind || title || "tool");
  const args =
    typeof tool.rawInput === "string" ? tool.rawInput : JSON.stringify(tool.rawInput ?? {});
  return {
    name,
    ...(title ? { title } : {}),
    ...(kind ? { kind } : {}),
    ...(locations ? { locations } : {}),
    arguments: args,
  };
}

export function toolItemType(name: string, kind?: string): string {
  const lower = name.toLowerCase();
  const k = (kind ?? "").toLowerCase();
  if (lower.startsWith("mcp__") || lower.startsWith("run mcp_")) return "mcpToolCall";
  if (
    k === "execute" ||
    ["bash", "exec_command", "run_command", "shell", "powershell"].includes(lower)
  )
    return "commandExecution";
  if (
    k === "edit" ||
    k === "delete" ||
    k === "move" ||
    [
      "apply_patch",
      "edit",
      "edit_file",
      "write",
      "write_file",
      "multiedit",
      "replace_file_content",
      "multi_replace_file_content",
    ].includes(lower)
  )
    return "fileChange";
  if (lower === "web_search" || lower === "websearch" || lower === "search_web") return "webSearch";
  if (lower === "view_image" || lower === "imageview") return "imageView";
  return "dynamicToolCall";
}

const TRUSTED_KITE_TITLE_TOOLS = new Set([
  "mcp__kite_acp__kite_session_title",
  "mcp_kite_acp_kite_session_title",
]);

/**
 * Returns true ONLY for the exact bound Kite `kite_acp` session-title MCP tool.
 * Never trusts human display `title`, `rawInput` arguments, or foreign-server suffixes.
 * All supplied server and structured name fields must agree (no short-circuiting).
 */
export function isSessionTitleTool(tool: ObjectValue | string | undefined): boolean {
  if (typeof tool === "string") {
    return TRUSTED_KITE_TITLE_TOOLS.has(tool.trim().toLowerCase());
  }
  if (!tool || typeof tool !== "object" || Array.isArray(tool)) return false;
  const meta = optionalObject(tool._meta);
  const claudeMeta = optionalObject(meta.claudeCode);

  // Check ALL supplied server fields — never short-circuit on the first non-empty field.
  const servers = [
    optionalString(meta.mcpServer),
    optionalString(meta.mcp_server),
    optionalString(meta.server),
    optionalString(tool.server),
  ]
    .map((v) => v.trim().toLowerCase())
    .filter(Boolean);
  if (servers.some((srv) => srv !== "kite_acp")) return false;
  const hasKiteServer = servers.length > 0;

  // Gather only structured tool identity fields (never display `title` or `rawInput`).
  const names = [
    optionalString(tool.toolName),
    optionalString(tool.name),
    optionalString(meta.toolName),
    optionalString(claudeMeta.toolName),
  ]
    .map((v) => v.trim().toLowerCase())
    .filter(Boolean);

  if (names.length === 0) return false;
  for (const name of names) {
    if (TRUSTED_KITE_TITLE_TOOLS.has(name)) continue;
    if (name === "kite_session_title" && hasKiteServer) continue;
    return false;
  }
  return true;
}
