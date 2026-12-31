import { createHash } from "node:crypto";
import { type ObjectValue, object, optionalString, parse } from "@kite/protocol";
import { optionalObject } from "@kite/runtime/socket";

const sha256Hex = (value: string): string =>
  createHash("sha256").update(value, "utf8").digest("hex");

// Checkpoints form a contiguous suffix until the owner commits a normal
// response_item. Readers see the same stable item ID throughout.
export function checkpointMessage(parts: ObjectValue[]): ObjectValue | undefined {
  const first = parts[0];
  if (!first || !optionalString(first.id)) return;
  const prefix = optionalObject(first.payload).prefix;
  if (!Array.isArray(prefix)) return;
  const text = parts.map((part) => optionalString(optionalObject(part.payload).text)).join("");
  let revision: number | undefined;
  let stampedRawBytes: number | undefined;
  let stampedRawSha256: string | undefined;
  for (const part of parts) {
    const p = optionalObject(part.payload);
    const rev = p._kite_stream_revision;
    if (typeof rev === "number" && Number.isSafeInteger(rev) && rev >= 0) {
      revision = revision === undefined ? rev : Math.max(revision, rev);
    }
    if (
      typeof p._kite_stream_raw_bytes === "number" &&
      Number.isSafeInteger(p._kite_stream_raw_bytes) &&
      p._kite_stream_raw_bytes >= 0 &&
      typeof p._kite_stream_raw_sha256 === "string" &&
      /^[0-9a-f]{64}$/.test(p._kite_stream_raw_sha256)
    ) {
      stampedRawBytes = p._kite_stream_raw_bytes;
      stampedRawSha256 = p._kite_stream_raw_sha256;
    }
  }
  const rawBlocks = [...prefix, { type: "text", text }];
  const fallbackRaw = rawBlocks
    .map((block) => optionalObject(block))
    .filter((block) => block.type === "text")
    .map((block) => optionalString(block.text))
    .join("\n");
  const rawBytes = stampedRawBytes ?? Buffer.byteLength(fallbackRaw, "utf8");
  const rawSha256 = stampedRawSha256 ?? sha256Hex(fallbackRaw);
  const lastTimestamp = parts.at(-1)?.timestamp ?? first.timestamp;
  return {
    type: "response_item",
    id: first.id,
    ...(typeof lastTimestamp === "string" || typeof lastTimestamp === "number"
      ? { timestamp: lastTimestamp }
      : {}),
    payload: {
      type: "message",
      role: "assistant",
      content: rawBlocks,
      _kite_stream_final: false,
      _kite_stream_raw_bytes: rawBytes,
      _kite_stream_raw_sha256: rawSha256,
      ...(revision !== undefined ? { _kite_stream_revision: revision } : {}),
    },
  };
}

/** Fold a bounded history window. Old managed owners appended the entire
 * growing message for every chunk. Replace in first-seen order within a turn,
 * preserving tool order and independent messages with identical text. */
export function historyRows(lines: string[], managed: boolean, strict = false): ObjectValue[] {
  const rows: ObjectValue[] = [];
  const messages = new Map<string, number>();
  let progress: ObjectValue[] = [];
  function push(row: ObjectValue) {
    const payload = optionalObject(row.payload);
    if (
      row.type === "event_msg" &&
      ["task_started", "task_complete", "task_aborted"].includes(optionalString(payload.type))
    )
      messages.clear();
    if (
      managed &&
      row.type === "response_item" &&
      payload.type === "message" &&
      payload.role === "assistant" &&
      typeof row.id === "string" &&
      row.id
    ) {
      const index = messages.get(row.id);
      if (index !== undefined) {
        rows[index] = row;
        return;
      }
      messages.set(row.id, rows.length);
    }
    rows.push(row);
  }
  for (const line of lines) {
    if (!line.trim()) continue;
    let row: ObjectValue;
    try {
      row = object(parse(line));
    } catch (error) {
      if (strict) throw error;
      continue;
    }
    if (managed && row.type === "kite_stream") {
      const startsNewRun =
        progress.length > 0 &&
        (progress.at(-1)?.id !== row.id || Array.isArray(optionalObject(row.payload).prefix));
      if (startsNewRun) {
        // Fold an orphaned kite_stream run for a different message ID before starting the next run.
        if (progress.at(-1)?.id !== row.id) {
          const orphan = checkpointMessage(progress);
          if (orphan) push(orphan);
        }
        progress = [];
      }
      progress.push(row);
      continue;
    }
    if (progress.length) {
      const orphan = checkpointMessage(progress);
      // Only discard progress when immediately superseded by its final response_item.
      if (orphan && !(row.type === "response_item" && row.id === orphan.id)) push(orphan);
      progress = [];
    }
    push(row);
  }
  const live = checkpointMessage(progress);
  if (live) push(live);
  return rows;
}
