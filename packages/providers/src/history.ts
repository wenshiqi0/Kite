import { createHash } from "node:crypto";
import {
  closeSync,
  existsSync,
  fstatSync,
  openSync,
  readSync,
  realpathSync,
  rmSync,
  statSync,
} from "node:fs";
import { isAbsolute, join } from "node:path";
import {
  check,
  type Json,
  MAX_FILE,
  type ObjectValue,
  object,
  optionalString,
  parse,
} from "@kite/protocol";
import { atomic, locked, privateDir, readJson, sha256 } from "@kite/runtime";
import { optionalObject } from "@kite/runtime/socket";
import { normalizedSessionTitle, stateDir } from "./catalog";
import { checkpointMessage } from "./managed-history";
import { contentFingerprint, projectContent, storeToolText } from "./media";
import {
  extractOutputAnchor,
  INLINE_TOOL_BYTES,
  previewArguments,
  truncateUtf8,
} from "./tool-preview";
import { storeGeneratedBytes, storeGeneratedImage } from "./uploads";

export { previewArguments };

const LIMIT = 2 * 1024 * 1024;
const BLOCK = 64 * 1024;

// A window belongs to one open file and one size snapshot. Keep both sides
// of a boundary for reverse scans. Returned slices must not be overwritten.
class HistoryReader {
  private blocks = new Map<number, Buffer>();
  private digestState?: { end: number; hash: ReturnType<typeof createHash> };
  constructor(
    readonly fd: number,
    readonly size = fstatSync(fd).size,
  ) {}

  /** Check the entire prefix, even if a long final record survived a rewrite.
   * Extend the same digest for a later boundary in this file snapshot. */
  anchor(end: number): string {
    check(Number.isSafeInteger(end) && end >= 0 && end <= this.size, "invalid history boundary");
    if (!this.digestState || this.digestState.end > end) {
      this.digestState = { end: 0, hash: createHash("sha256") };
    }
    const state = this.digestState;
    while (state.end < end) {
      const bytes = this.chunk(state.end).subarray(0, end - state.end);
      state.hash.update(bytes);
      state.end += bytes.length;
    }
    return state.hash.copy().digest("hex");
  }

  chunk(position: number): Buffer {
    if (position >= this.size) return Buffer.alloc(0);
    const start = position - (position % BLOCK);
    let block = this.blocks.get(start);
    if (!block) {
      block = Buffer.allocUnsafe(Math.min(BLOCK, this.size - start));
      let filled = 0;
      while (filled < block.length) {
        const n = readSync(this.fd, block, filled, block.length - filled, start + filled);
        check(n > 0, "history source changed during read");
        filled += n;
      }
      const oldest = this.blocks.keys().next().value;
      if (this.blocks.size >= 2 && oldest !== undefined) this.blocks.delete(oldest);
      this.blocks.set(start, block);
    }
    return block.subarray(position - start);
  }

  private completeEnd: number | undefined;
  lastComplete(): number {
    if (this.completeEnd !== undefined) return this.completeEnd;
    let end = this.size;
    while (end > 0) {
      const start = Math.floor((end - 1) / BLOCK) * BLOCK;
      const nl = this.chunk(start).lastIndexOf(10);
      if (nl >= 0) {
        this.completeEnd = start + nl + 1;
        return this.completeEnd;
      }
      end = start;
    }
    this.completeEnd = 0;
    return 0;
  }
  prefix(position: number): Buffer {
    const first = this.chunk(position).subarray(0, 1024);
    if (first.length === 1024 || position + first.length >= this.size) return first;
    return Buffer.concat([
      first,
      this.chunk(position + first.length).subarray(0, 1024 - first.length),
    ]);
  }
}

interface SourceLine {
  start: number;
  end: number;
  text: string | null;
  complete: boolean;
}
/** Strip image_url values while scanning, without retaining inline base64 strings. */
export function sourceLine(
  source: number | HistoryReader,
  start: number,
  limit: number,
  generated = false,
): SourceLine {
  const reader = typeof source === "number" ? new HistoryReader(source) : source;
  const parts: Buffer[] = [];
  let size = 0,
    position = start,
    skip = false,
    escaped = false,
    sawBase64 = false,
    carry = Buffer.alloc(0),
    complete = false;
  const emit = (b: Buffer) => {
    if (size <= limit) {
      const part = b.subarray(0, Math.max(0, limit + 1 - size));
      parts.push(part);
      size += part.length;
    }
  };
  while (true) {
    let chunk = reader.chunk(position);
    if (!chunk.length) break;
    const nl = chunk.indexOf(10);
    if (nl >= 0) {
      chunk = chunk.subarray(0, nl + 1);
      complete = true;
    }
    position += chunk.length;
    if (generated) {
      emit(chunk);
    } else {
      let data = Buffer.concat([carry, chunk]);
      carry = Buffer.alloc(0);
      while (data.length) {
        if (skip) {
          let at = -1;
          for (let i = 0; i < data.length; i++) {
            const c = data[i];
            if (c === 34 && !escaped) {
              at = i;
              break;
            }
            escaped = c === 92 ? !escaped : false;
          }
          if (at < 0) {
            data = Buffer.alloc(0);
            continue;
          }
          skip = false;
          escaped = false;
          data = data.subarray(at + 1);
        } else {
          const text = data.toString("latin1");
          if (!sawBase64 && /"type"\s*:\s*"base64"|"media_type"\s*:\s*"image\//.test(text)) {
            sawBase64 = true;
          }
          const pattern = sawBase64 ? /"(image_url|data)"\s*:\s*"/ : /"(image_url)"\s*:\s*"/;
          const match = pattern.exec(text);
          if (match) {
            const key = match[1] ?? "image_url";
            emit(Buffer.concat([data.subarray(0, match.index), Buffer.from(`"${key}":""`)]));
            data = data.subarray(match.index + match[0].length);
            skip = true;
          } else {
            if (data.length > 64) emit(data.subarray(0, -64));
            carry = data.subarray(-64);
            break;
          }
        }
      }
    }
    if (complete) break;
  }
  emit(carry);
  return {
    start,
    end: position,
    text: size <= limit ? Buffer.concat(parts).toString() : null,
    complete,
  };
}

interface ClaudeTitleCacheEntry {
  version: 2;
  device: string;
  inode: string;
  stamp: string;
  size: number;
  headHash: string;
  tailHash: string;
  offset: number;
  anchor: string;
  title?: string;
}

const claudeTitleMemo = new Map<string, ClaudeTitleCacheEntry>();

function edgeDigests(reader: HistoryReader): { headHash: string; tailHash: string } {
  const headLen = Math.min(4096, reader.size);
  const headHash = sha256(reader.chunk(0).subarray(0, headLen));
  const tailStart = Math.max(0, reader.size - 4096);
  const tailLen = reader.size - tailStart;
  const tailPart = reader.chunk(tailStart).subarray(0, tailLen);
  const tailBuf =
    tailPart.length === tailLen
      ? tailPart
      : Buffer.concat([
          tailPart,
          reader.chunk(tailStart + tailPart.length).subarray(0, tailLen - tailPart.length),
        ]);
  return { headHash, tailHash: sha256(tailBuf) };
}

/** Titles can predate the question tail by many pages. Read forward using
 * bounded history blocks and cache incremental scan progress keyed by
 * (dev, ino, head/tail digests, anchor) so untitled Claude sessions do not
 * rescan from byte 0 while still detecting same-size rewrites. */
export function firstClaudeTitle(file: string): string | undefined {
  let realPath = file;
  try {
    realPath = realpathSync(file);
  } catch {
    /* fall back to provided path */
  }
  const cachePath = join(
    privateDir(join(stateDir(), "history")),
    `claude-title-${sha256(realPath)}.json`,
  );
  const fd = openSync(file, "r");
  try {
    const stat = fstatSync(fd, { bigint: true });
    const size = Number(stat.size);
    const device = String(stat.dev);
    const inode = String(stat.ino);
    const stamp = `${stat.mtimeNs}:${stat.ctimeNs}`;
    const reader = new HistoryReader(fd, size);
    const { headHash, tailHash } = edgeDigests(reader);

    let saved = claudeTitleMemo.get(realPath);
    if (!saved && existsSync(cachePath)) {
      try {
        const raw = object(readJson(cachePath, 64 * 1024));
        if (
          raw.version === 2 &&
          typeof raw.device === "string" &&
          typeof raw.inode === "string" &&
          typeof raw.stamp === "string" &&
          typeof raw.size === "number" &&
          Number.isSafeInteger(raw.size) &&
          typeof raw.headHash === "string" &&
          typeof raw.tailHash === "string" &&
          typeof raw.offset === "number" &&
          Number.isSafeInteger(raw.offset) &&
          typeof raw.anchor === "string"
        ) {
          saved = {
            version: 2,
            device: raw.device,
            inode: raw.inode,
            stamp: raw.stamp,
            size: raw.size,
            headHash: raw.headHash,
            tailHash: raw.tailHash,
            offset: raw.offset,
            anchor: raw.anchor,
            ...(typeof raw.title === "string" ? { title: raw.title } : {}),
          };
        }
      } catch {
        /* ignore corrupt cache */
      }
    }

    let offset = 0;
    let found: string | undefined;
    if (saved && saved.device === device && saved.inode === inode) {
      if (
        saved.size === size &&
        saved.stamp === stamp &&
        saved.headHash === headHash &&
        saved.tailHash === tailHash
      ) {
        claudeTitleMemo.set(realPath, saved);
        return saved.title;
      }
      if (
        saved.size < size &&
        saved.offset >= 0 &&
        saved.offset <= saved.size &&
        reader.anchor(saved.offset) === saved.anchor
      ) {
        if (saved.title) {
          const refreshed: ClaudeTitleCacheEntry = { ...saved, size, stamp, headHash, tailHash };
          claudeTitleMemo.set(realPath, refreshed);
          return saved.title;
        }
        offset = saved.offset;
      }
    }

    let lastCompleteOffset = offset;
    while (offset < size) {
      const row = sourceLine(reader, offset, LIMIT, true);
      if (!row.complete) break;
      offset = row.end;
      lastCompleteOffset = row.end;
      if (!row.text || !(row.text.includes("ai-title") || row.text.includes("custom-title")))
        continue;
      let entry: ObjectValue;
      try {
        entry = object(parse(row.text));
      } catch {
        continue;
      }
      const title =
        entry.type === "ai-title"
          ? normalizedSessionTitle(entry.aiTitle)
          : entry.type === "custom-title"
            ? normalizedSessionTitle(entry.customTitle)
            : undefined;
      if (title) {
        found = title;
        break;
      }
    }
    const nextEntry: ClaudeTitleCacheEntry = {
      version: 2,
      device,
      inode,
      stamp,
      size,
      headHash,
      tailHash,
      offset: lastCompleteOffset,
      anchor: reader.anchor(lastCompleteOffset),
      ...(found ? { title: found } : {}),
    };
    claudeTitleMemo.set(realPath, nextEntry);
    try {
      atomic(cachePath, nextEntry);
    } catch {
      /* best-effort cache persistence */
    }
    return found;
  } finally {
    closeSync(fd);
  }
}

export function displayLine(
  source: number | HistoryReader,
  start: number,
  limit: number,
  cwd = "",
  toolDetailsProvider?: string,
): SourceLine {
  const reader = typeof source === "number" ? new HistoryReader(source) : source;
  const prefix = reader.prefix(start).toString();
  if (
    !/"(?:image_generation_call|image_generation_end|ImageGeneration|image_gen\.generation)"/.test(
      prefix,
    )
  )
    return contentLine(reader, start, limit, cwd, toolDetailsProvider);
  const row = sourceLine(reader, start, Math.ceil(MAX_FILE / 3) * 4 + limit, true);
  if (!row.complete) return { ...row, text: null };
  if (row.text === null) {
    const id =
      /"(?:id|call_id)"\s*:\s*"([^"\\]{1,256})"/.exec(prefix)?.[1] || `image-offset-${start}`;
    return {
      ...row,
      text: JSON.stringify({
        type: "response_item",
        payload: {
          type: "image_generation_call",
          id,
          status: "completed",
          _kite_image_error: "generated image exceeds 25 MiB",
        },
      }),
    };
  }
  let record: ObjectValue;
  try {
    record = object(parse(row.text));
  } catch {
    return { ...row, text: "" };
  }
  const rawPayload = record.payload;
  if (!rawPayload || typeof rawPayload !== "object" || Array.isArray(rawPayload)) {
    return contentLine(reader, start, limit, cwd, toolDetailsProvider);
  }
  let payload = optionalObject(rawPayload);
  if (
    record.type === "event_msg" &&
    ["item_completed", "item_started"].includes(optionalString(payload.type))
  ) {
    const item = optionalObject(payload.item);
    if (
      item.type === "ImageGeneration" ||
      (item.type === "Extension" && item.kind === "image_gen.generation")
    ) {
      payload = {
        ...item,
        type: "image_generation_call",
        saved_path: item.savedPath ?? item.saved_path,
      };
      record = { ...record, type: "response_item", payload };
    }
  }
  if (record.type === "event_msg" && payload.type === "image_generation_end") {
    record.type = "response_item";
    payload.type = "image_generation_call";
    payload.id = payload.call_id;
  } else if (record.type !== "response_item" || payload.type !== "image_generation_call")
    return contentLine(reader, start, limit, cwd, toolDetailsProvider);
  const encoded = payload.result;
  delete payload.result;
  delete payload.encrypted_content;
  payload._kite_images = [];
  try {
    if (typeof encoded === "string" && encoded)
      payload._kite_images = [storeGeneratedImage(encoded)];
    else if (payload.saved_path && payload.status === "completed") {
      const path = String(payload.saved_path);
      check(isAbsolute(path), "invalid generated image path");
      const file = openSync(path, "r");
      try {
        const info = fstatSync(file);
        check(info.isFile() && info.size <= MAX_FILE, "invalid generated image file");
        const data = Buffer.alloc(info.size);
        check(readSync(file, data) === data.length, "generated image changed");
        payload._kite_images = [storeGeneratedBytes(data)];
      } finally {
        closeSync(file);
      }
    }
  } catch (error) {
    payload._kite_image_error = error instanceof Error ? error.message : "invalid generated image";
  }
  return { ...row, text: JSON.stringify(record) };
}
// Match serde_json's sorted-key record identity before presentation changes it.
function sourceIdentity(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(sourceIdentity).join(",")}]`;
  if (value && typeof value === "object")
    return `{${Object.keys(value)
      .sort()
      .filter((key) => key !== "_kite_offset")
      .map(
        (key) =>
          `${JSON.stringify(key)}:${sourceIdentity(key === "image_url" && typeof (value as Record<string, unknown>)[key] === "string" ? "" : (value as Record<string, unknown>)[key])}`,
      )
      .join(",")}}`;
  return JSON.stringify(value) ?? "null";
}
function liveMessage(
  reader: HistoryReader,
  end: number,
  id: unknown,
  limit: number,
): ObjectValue | undefined {
  if (end < reader.lastComplete()) {
    // Only emit at the end of a kite_stream run, and skip if immediately
    // superseded by a normal response_item with the same ID. Orphaned
    // non-EOF runs (e.g. crash followed by task_aborted) are still folded.
    const nextLine = sourceLine(reader, end, limit, true);
    if (nextLine.text) {
      try {
        const next = object(parse(nextLine.text));
        if (
          (next.type === "kite_stream" && next.id === id) ||
          (next.type === "response_item" && next.id === id)
        )
          return;
      } catch {
        /* fold orphaned checkpoint run when trailing row is non-JSON */
      }
    }
  }
  const parts: ObjectValue[] = [];
  for (const [pos] of reverseRanges(reader, end)) {
    if (end - pos > limit) throw new Error("stream checkpoint exceeds history limit");
    const line = sourceLine(reader, pos, limit, true);
    if (!line.text) return;
    const part = object(parse(line.text));
    if (part.type !== "kite_stream" || part.id !== id) return;
    parts.push(part);
    if (Array.isArray(optionalObject(part.payload).prefix))
      return checkpointMessage(parts.reverse());
  }
  return undefined;
}

function contentLine(
  reader: HistoryReader,
  start: number,
  limit: number,
  cwd: string,
  toolDetailsProvider?: string,
): SourceLine {
  const row = sourceLine(reader, start, 40 * 1024 * 1024, true);
  if (!row.complete) return { ...row, text: null };
  // Keep controls/oversized input scanning bounded even when media is too large.
  if (row.text === null) return sourceLine(reader, start, limit);
  try {
    let record = object(parse(row.text));
    if (record.type === "kite_stream") {
      const live = liveMessage(reader, row.end, record.id, limit);
      if (!live) return { ...row, text: "" };
      record = live;
    }
    const payload = object(
      record.type === "response_item" ? record.payload : (record.message ?? {}),
    );
    const hasExplicitId =
      typeof record.uuid === "string" ||
      typeof record.id === "string" ||
      typeof payload.id === "string" ||
      typeof payload.call_id === "string";
    record._kite_record_id = sha256(
      hasExplicitId ? sourceIdentity(record) : `${start}:${sourceIdentity(record)}`,
    );
    payload._kite_content_fingerprint ||= contentFingerprint(payload.content);
    // Stamp exact pre-projection raw checkpoint boundary metadata before projectContent
    // replaces inline Markdown links/images with attachment blocks.
    if (
      payload._kite_stream_final === false &&
      (typeof payload._kite_stream_raw_bytes !== "number" ||
        typeof payload._kite_stream_raw_sha256 !== "string")
    ) {
      const rawText =
        typeof payload.content === "string"
          ? payload.content
          : Array.isArray(payload.content)
            ? payload.content
                .map((b) => optionalObject(b))
                .filter((b) => b.type === "text")
                .map((b) => optionalString(b.text))
                .join("\n")
            : "";
      payload._kite_stream_raw_bytes = Buffer.byteLength(rawText, "utf8");
      payload._kite_stream_raw_sha256 = sha256(rawText);
    }
    if (Array.isArray(payload.content) || typeof payload.content === "string")
      payload.content = projectContent(payload.content, cwd);
    if (Array.isArray(payload.output)) payload.output = projectContent(payload.output, cwd);
    if (toolDetailsProvider) {
      try {
        record = deferToolDetails(record, toolDetailsProvider);
      } catch {
        // Keep the original tool data if storing an attachment fails.
      }
    }
    const text = JSON.stringify(record);
    return { ...row, text: Buffer.byteLength(text) <= limit ? text : null };
  } catch {
    return { ...row, text: "" };
  }
}
function encodeControls(rows: ObjectValue[]): Buffer {
  const result = Buffer.from(rows.map((r) => `${JSON.stringify(r)}\n`).join(""));
  check(result.length <= 1024 * 1024, "question history index exceeds transport capacity");
  return result;
}

export async function invalidateQuestionCache(file: string): Promise<void> {
  if (!existsSync(file)) return;
  const cache = join(privateDir(join(stateDir(), "history")), `${sha256(realpathSync(file))}.json`);
  await locked(`${cache}.lock`, () => {
    rmSync(cache, { force: true });
  });
}

export async function questionRecords(file: string, rebuild = false): Promise<Buffer> {
  const cache = join(privateDir(join(stateDir(), "history")), `${sha256(realpathSync(file))}.json`);
  return locked(`${cache}.lock`, () => {
    const fd = openSync(file, "r");
    try {
      const stat = fstatSync(fd, { bigint: true });
      const size = Number(stat.size);
      const reader = new HistoryReader(fd, size);
      const stamp = `${stat.mtimeNs}:${stat.ctimeNs}`;
      const identity = { version: 8, device: String(stat.dev), inode: String(stat.ino) };
      let offset = 0,
        rows: ObjectValue[] = [];
      if (!rebuild && existsSync(cache)) {
        try {
          // The wire payload can use a full MiB before the cache envelope.
          const saved = object(readJson(cache, LIMIT));
          if (
            saved.version === identity.version &&
            saved.device === identity.device &&
            saved.inode === identity.inode &&
            typeof saved.offset === "number" &&
            Number.isSafeInteger(saved.offset) &&
            typeof saved.size === "number" &&
            Number.isSafeInteger(saved.size) &&
            saved.offset >= 0 &&
            saved.offset <= saved.size &&
            ((saved.size < size && saved.anchor === reader.anchor(saved.offset)) ||
              (saved.size === size && saved.stamp === stamp)) &&
            Array.isArray(saved.rows)
          ) {
            rows = saved.rows.map(object);
            if (saved.size === size) return encodeControls(rows);
            offset = saved.offset;
          }
        } catch {
          // A partial or invalid cache must never advance the scan cursor.
          rows = [];
        }
      }
      const calls = new Set(
        rows
          .filter((r) => object(r.payload).type === "function_call")
          .map((r) => object(r.payload).call_id),
      );
      while (offset < size) {
        const row = sourceLine(reader, offset, LIMIT);
        if (!row.complete) break;
        offset = row.end;
        if (!row.text) continue;
        try {
          let r = object(parse(row.text));
          if (!["response_item", "event_msg"].includes(String(r.type))) continue;
          const p = object(r.payload);
          let keep = false;
          if (
            r.type === "event_msg" &&
            ["task_complete", "task_aborted"].includes(String(p.type))
          ) {
            r = {
              type: "event_msg",
              payload: {
                type: p.type,
                turn_id: String(p.turn_id || row.start),
                failed: p.failed === true || p.error != null,
              },
            };
            keep = true;
          } else if (
            p.type === "function_call" &&
            (p.name === "request_user_input_async" ||
              p.name === "ask_question" ||
              p.name === "Run ask_question") &&
            p.call_id
          ) {
            calls.add(p.call_id);
            keep = true;
          } else if (p.type === "function_call_output" && calls.has(p.call_id)) keep = true;
          else if (p.type === "message" && p.role === "user") {
            let text = (Array.isArray(p.content) ? p.content : [])
              .map(object)
              .filter((v) => typeof v.text === "string");
            if (!text.some((v) => String(v.text).includes("<send_user_message_question_reply>"))) {
              const marker = ["<environment_context>", "<turn_aborted>"].find((tag) =>
                String(text[0]?.text || "").startsWith(tag),
              );
              text = marker ? [{ type: "input_text", text: marker }] : [];
            }
            r = {
              type: "response_item",
              payload: { type: "message", role: "user", content: text },
            };
            keep = true;
          }
          if (keep) rows.push(r);
        } catch {
          /* non-control provider record */
        }
      }
      const lastTerminal = rows.findLastIndex((r) => r.type === "event_msg");
      const compact: ObjectValue[] = [];
      for (const [i, r] of rows.entries()) {
        if (r.type === "event_msg" && i !== lastTerminal) continue;
        const p = object(r.payload);
        if (
          p.role === "user" &&
          JSON.stringify(p.content) === "[]" &&
          JSON.stringify(compact.at(-1)) === JSON.stringify(r)
        )
          continue;
        compact.push(r);
      }
      const result = encodeControls(compact);
      atomic(cache, {
        ...identity,
        stamp,
        size,
        offset,
        anchor: reader.anchor(offset),
        rows: compact,
      });
      return result;
    } finally {
      closeSync(fd);
    }
  });
}
function* reverseRanges(reader: HistoryReader, end: number): Generator<[number, number]> {
  let position = end,
    lineEnd = end;
  while (position) {
    const start = Math.floor((position - 1) / BLOCK) * BLOCK;
    const block = reader.chunk(start).subarray(0, position - start);
    let index = block.length;
    while (true) {
      index = block.lastIndexOf(10, index - 1);
      if (index < 0) break;
      const lineStart = start + index + 1;
      if (lineStart < lineEnd) yield [lineStart, lineEnd];
      lineEnd = lineStart;
      if (index === 0) break;
    }
    position = start;
  }
  if (lineEnd) yield [0, lineEnd];
}
export function cursorPosition(
  value: string,
  info: { dev: number; ino: number; size: number },
): number {
  check(/^\d+:\d+:\d+:\d+$/.test(value) && value.length <= 128, "invalid history cursor");
  const [d, i, p, s] = value.split(":").map(Number);
  check(
    d === info.dev &&
      i === info.ino &&
      p !== undefined &&
      s !== undefined &&
      p >= 0 &&
      p <= s &&
      s <= info.size,
    "history source changed; reopen the latest page",
  );
  return p;
}

export interface HistoryCursor {
  end: string;
  anchor: string;
  controls_stamp: string;
}

export function parseHistoryCursor(value: unknown): HistoryCursor | undefined {
  const { end, anchor, controls_stamp } = optionalObject(value);
  if (
    typeof end !== "string" ||
    end.length > 128 ||
    !/^\d+:\d+:\d+:\d+$/.test(end) ||
    ![anchor, controls_stamp].every((v) => typeof v === "string" && /^[0-9a-f]{64}$/.test(v))
  )
    return;
  return { end, anchor: String(anchor), controls_stamp: String(controls_stamp) };
}

const displayRecord = (r: ObjectValue, provider: string) => {
  if (provider === "claude") return r.type === "user" || r.type === "assistant";
  const payload = object(r.payload);
  if (r.type === "event_msg")
    return (
      ["task_complete", "task_aborted"].includes(String(payload.type)) && payload.error != null
    );
  return (
    r.type === "response_item" &&
    [
      "message",
      "function_call",
      "custom_tool_call",
      "computer_call",
      "function_call_output",
      "custom_tool_call_output",
      "computer_call_output",
      "image_generation_call",
    ].includes(String(payload.type))
  );
};
function deferToolInput(tool: ObjectValue, provider: string): void {
  // Some tools supply a visible user message or question. Their arguments
  // participate in the conversation itself and are kept for its projection.
  if (
    [
      "send_message_to_user_async",
      "request_user_input",
      "request_user_input_async",
      "ask_question",
      "Run ask_question",
    ].includes(optionalString(tool.name))
  )
    return;
  const claude = provider === "claude";
  const input = claude
    ? JSON.stringify(tool.input ?? null, null, 2)
    : optionalString(tool.arguments) ||
      optionalString(tool.input) ||
      JSON.stringify(tool.action ?? null);
  if (Buffer.byteLength(input) <= INLINE_TOOL_BYTES) return;
  try {
    tool._kite_arguments_file = storeToolText(input, "arguments.txt");
  } catch {
    // Even if full arguments exceed MAX_FILE (25 MiB), still replace inline
    // bytes with the bounded semantic preview so the row remains readable.
    const clipped = truncateUtf8(input, MAX_FILE);
    try {
      tool._kite_arguments_file = storeToolText(clipped.text, "arguments.txt");
    } catch {
      /* keep preview without attachment */
    }
  }
  const preview = previewArguments(input, optionalString(tool.name));
  if (claude) {
    tool.input = preview;
  } else {
    tool.arguments = JSON.stringify(preview);
    delete tool.input;
    delete tool.action;
  }
}

function deferToolOutput(tool: ObjectValue, field: "output" | "content"): void {
  const payload = tool[field];
  const blocks = Array.isArray(payload) ? payload.map(optionalObject) : undefined;
  const text = blocks
    ? blocks.flatMap((block) => (typeof block.text === "string" ? [block.text] : [])).join("\n")
    : optionalString(payload);
  if (Buffer.byteLength(text) <= INLINE_TOOL_BYTES) return;
  // Question answer conversion still needs the provider's structured result.
  if (field === "output" && text.trimStart().startsWith("{")) {
    let result: ObjectValue = {};
    try {
      result = optionalObject(parse(text));
    } catch {
      /* Ordinary tool text. */
    }
    if (result.answers !== undefined) return;
  }
  try {
    tool._kite_output_file = storeToolText(text, "output.txt");
  } catch {
    const clipped = truncateUtf8(text, MAX_FILE);
    try {
      tool._kite_output_file = storeToolText(clipped.text, "output.txt");
    } catch {
      /* strip oversized inline output even if attachment storage fails */
    }
  }
  const anchor = extractOutputAnchor(text);
  // Keep projected attachment descriptors in the timeline and preserve
  // session_id / CommandId anchor lines for wait/poll origin resolution.
  if (blocks) {
    const nonText = blocks.filter((block) => typeof block.text !== "string");
    tool[field] = anchor ? [{ type: "text", text: anchor }, ...nonText] : nonText;
  } else {
    tool[field] = anchor;
  }
}

function deferToolDetails(record: ObjectValue, provider: string): ObjectValue {
  if (provider === "claude") {
    const message = optionalObject(record.message);
    if (!Array.isArray(message.content)) return record;
    const content: Json[] = [];
    for (const entry of message.content) {
      const raw = optionalObject(entry);
      // Private Claude thinking/signature blocks are never rendered and can push rows over 4 MiB.
      if (raw.type === "thinking" || raw.type === "redacted_thinking") continue;
      if (raw.type === "tool_use") {
        const block = { ...raw };
        deferToolInput(block, provider);
        content.push(block);
      } else if (raw.type === "tool_result") {
        const block = { ...raw };
        deferToolOutput(block, "content");
        content.push(block);
      } else {
        content.push(entry);
      }
    }
    const compact: ObjectValue = { ...record, message: { ...message, content } };
    // Claude's native result mirrors the canonical tool_result content.
    delete compact.toolUseResult;
    return compact;
  }
  if (record.type !== "response_item") return record;
  const tool = { ...optionalObject(record.payload) };
  if (["function_call", "custom_tool_call", "computer_call"].includes(optionalString(tool.type)))
    deferToolInput(tool, provider);
  else if (
    ["function_call_output", "custom_tool_call_output", "computer_call_output"].includes(
      optionalString(tool.type),
    )
  )
    deferToolOutput(tool, "output");
  else return record;
  return { ...record, payload: tool };
}

export async function historyProjection(
  file: string,
  before?: string,
  after?: string,
  provider = "codex",
  window?: string,
  knownControls?: string,
  lazyToolDetails = false,
  anchor?: string,
): Promise<Buffer> {
  check(!(before && after), "choose one history direction");
  check(
    knownControls === undefined || knownControls === "" || /^[0-9a-f]{64}$/.test(knownControls),
    "invalid history controls stamp",
  );
  const fd = openSync(file, "r");
  try {
    const info = fstatSync(fd),
      boundary = before || after ? cursorPosition(before || after || "", info) : info.size;
    const reader = new HistoryReader(fd, info.size);
    // A foreground refresh walks backwards from the tip. On append it stops
    // at the previous complete record, without replaying the preceding page.
    // A replaced, truncated or rewritten source starts a fresh recent window.
    let since: number | undefined;
    let reset = false;
    if (window && !before && !after && window !== "latest") {
      const [dev, ino, , size] = window.split(":").map(Number);
      if (dev === info.dev && ino === info.ino && size !== undefined && size <= info.size) {
        const offset = cursorPosition(window, info);
        reset = anchor !== undefined && reader.anchor(offset) !== anchor;
        if (!reset && size < info.size) since = offset;
      } else {
        reset = true;
      }
    }
    // A reset invalidates both the display cursor and the question index.
    const controls = provider === "claude" ? Buffer.alloc(0) : await questionRecords(file, reset);
    const controlsStamp = knownControls === undefined ? undefined : sha256(controls);
    const controlsUnchanged =
      !reset && controlsStamp !== undefined && controlsStamp === knownControls;
    const transmittedControls = controlsUnchanged ? Buffer.alloc(0) : controls;
    const transport = 4 * 1024 * 1024 - transmittedControls.length - 4096,
      pageBudget = Math.min(
        window ? (since !== undefined ? 512 : before ? 256 : 64) * 1024 : 1024 * 1024,
        transport,
      ),
      maxRows = window ? (since !== undefined ? 512 : before ? 256 : 64) : 2048;
    const header = reader.chunk(0);
    let cwd = "";
    for (const line of header.toString().split("\n").slice(0, 16)) {
      try {
        const row = object(parse(line));
        cwd ||= optionalString(row.cwd || optionalObject(row.payload).cwd);
      } catch {
        /* Only complete metadata rows can provide a working directory. */
      }
    }
    const rows: { start: number; end: number; text: string }[] = [];
    let total = 0;
    let joined = false;
    let limited = false;
    let lastCompletePos = boundary;
    const toolDetailsProvider = lazyToolDetails ? provider : undefined;
    function* records(): Generator<SourceLine> {
      if (after) {
        let pos = boundary;
        while (pos < info.size) {
          const row = displayLine(reader, pos, transport, cwd, toolDetailsProvider);
          if (!row.complete) break;
          lastCompletePos = row.end;
          yield row;
          pos = row.end;
        }
      } else {
        for (const [start, end] of reverseRanges(reader, boundary)) {
          if (since !== undefined && end <= since) {
            joined = true;
            break;
          }
          const row = displayLine(reader, start, transport, cwd, toolDetailsProvider);
          if (row.complete && row.end === end) yield row;
        }
      }
    }
    for (const row of records()) {
      const { start, end } = row;
      if (row.text === null) {
        const prefixBytes = reader.prefix(start).subarray(0, end - start);
        const oversizedDisplay =
          provider === "claude"
            ? /"type"\s*:\s*"(?:user|assistant)"/.test(prefixBytes.toString("utf8"))
            : prefixBytes.includes("response_item");
        check(!oversizedDisplay, "conversation record exceeds the history transport limit");
        continue;
      }
      let r: ObjectValue;
      try {
        r = object(parse(row.text));
        if (!displayRecord(r, provider)) continue;
      } catch {
        continue;
      }
      const text = `${JSON.stringify({ ...r, _kite_offset: start })}\n`;
      const bytes = Buffer.byteLength(text);
      if (rows.length && (rows.length >= maxRows || total + bytes > pageBudget)) {
        limited = true;
        break;
      }
      rows.push({ start, end, text });
      total += bytes;
      if (total >= pageBudget) {
        limited = true;
        break;
      }
    }
    if (!after) rows.reverse();
    const covered = joined && since !== undefined ? since : undefined;
    // Leading metadata does not warrant an empty "load older" gesture.
    const start =
        window && !after && !joined && !limited
          ? 0
          : (covered ?? rows[0]?.start ?? (after ? boundary : 0)),
      end = rows.at(-1)?.end ?? covered ?? (after ? lastCompletePos : boundary);
    const cursor = (n: number) => `${info.dev}:${info.ino}:${n}:${info.size}`;
    const page = {
      type: "kite_history_page",
      start: cursor(start),
      end: cursor(end),
      has_older: rows.length > 0 && start > 0,
      has_newer: rows.length > 0 && end < info.size && Boolean(before || after),
      ...(reset ? { reset: true } : {}),
      ...(controlsStamp === undefined
        ? {}
        : {
            controls_stamp: controlsStamp,
            controls_unchanged: controlsUnchanged,
            anchor: reader.anchor(end),
          }),
    };
    return Buffer.concat([
      Buffer.from(`kite-codex-history-v2\n${transmittedControls.length}\n`),
      transmittedControls,
      Buffer.from(`${JSON.stringify(page)}\n${rows.map((r) => r.text).join("")}`),
    ]);
  } finally {
    closeSync(fd);
  }
}

/**
 * Confirm a contiguous append using only identities and digests of assistant
 * text. The subscriber can promote its streamed text after checking the
 * digests. Mixed pages, source changes and gaps use the normal history read.
 */
export async function historyReceipt(
  file: string,
  provider: string,
  stamp: string,
  base: HistoryCursor,
) {
  if (provider === "claude") return;
  try {
    const info = statSync(file);
    const offset = cursorPosition(base.end, info);
    const previousSize = Number(base.end.split(":")[3]);
    if (previousSize >= info.size || info.size - offset > 1024 * 1024) return;

    const body = await historyProjection(
      file,
      undefined,
      undefined,
      provider,
      base.end,
      base.controls_stamp,
      true,
      base.anchor,
    );
    const lengthStart = body.indexOf(10) + 1;
    const controlsStart = body.indexOf(10, lengthStart) + 1;
    const controlsSize = Number(body.subarray(lengthStart, controlsStart - 1).toString());
    const displayStart = controlsStart + controlsSize;
    const rows = body.subarray(displayStart).toString().trimEnd().split("\n");
    const page = object(parse(rows.shift() || ""));
    const boundary = (cursor: string) => cursor.split(":").slice(0, 3).join(":");
    if (
      page.reset ||
      boundary(String(page.start)) !== boundary(base.end) ||
      historyStamp(file) !== stamp
    )
      return;

    const items = [];
    for (const row of rows) {
      const record = object(parse(row));
      const payload = optionalObject(record.payload);
      // Same explicit identity order as the Rust history reader. Owners
      // and their checkpoints put the message ID on the response record.
      const id = [payload.id, record.uuid, record.id].find((v) => typeof v === "string");
      const content = Array.isArray(payload.content) && payload.content;
      const part = content && content.length === 1 && optionalObject(content[0]);
      if (
        record.type !== "response_item" ||
        payload.type !== "message" ||
        payload.role !== "assistant" ||
        payload.phase === "analysis" ||
        payload.channel === "analysis" ||
        !id ||
        id.length > 256 ||
        !part ||
        part.type !== "text" ||
        typeof part.text !== "string" ||
        !part.text.trim()
      )
        return;
      const streamRevision = payload._kite_stream_revision;
      const streamFinal = payload._kite_stream_final;
      const streamRawBytes = payload._kite_stream_raw_bytes;
      const streamRawSha256 = payload._kite_stream_raw_sha256;
      items.push({
        id,
        offset: record._kite_offset,
        text_hash: sha256(part.text),
        intermediate: payload.phase === "commentary" || payload.channel === "commentary",
        source_fingerprint: payload._kite_content_fingerprint,
        ...(typeof streamRevision === "number" &&
        Number.isSafeInteger(streamRevision) &&
        streamRevision >= 0
          ? { stream_revision: streamRevision }
          : {}),
        ...(typeof streamFinal === "boolean" ? { stream_final: streamFinal } : {}),
        ...(typeof streamRawBytes === "number" &&
        Number.isSafeInteger(streamRawBytes) &&
        streamRawBytes >= 0
          ? { stream_raw_bytes: streamRawBytes }
          : {}),
        ...(typeof streamRawSha256 === "string" && /^[0-9a-f]{64}$/.test(streamRawSha256)
          ? { stream_raw_sha256: streamRawSha256 }
          : {}),
      });
    }
    return {
      base,
      page,
      items,
      controls: body.subarray(controlsStart, displayStart).toString(),
    };
  } catch {
    // The source may have changed while the catalogue observer was reading it.
    return;
  }
}
export function historyStamp(file: string): string {
  const s = statSync(file, { bigint: true });
  return `${s.dev}:${s.ino}:${s.size}:${s.mtimeNs}:media-v3`;
}
export function historyFiles(root: string, id: string): string[] {
  return Array.from(
    new Bun.Glob(`**/rollout-*-${id}.jsonl`).scanSync({
      cwd: root,
      absolute: true,
      onlyFiles: true,
    }),
  );
}
