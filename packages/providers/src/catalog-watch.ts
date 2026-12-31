import { once } from "node:events";
import { watch } from "node:fs";
import { gzipSync } from "node:zlib";
import type { Catalog } from "@kite/protocol";
import { lines } from "@kite/runtime";
import { catalogRead, catalogRoot, catalogStamp } from "./catalog";
import { parseHistoryCursor } from "./history";
import { terminalSnapshot, type WorkspaceInterest, workspaceSampler } from "./workspace-watch";

const MAX_WATCH_FRAME_BYTES = 4 * 1024 * 1024;
const FACTS_CHUNK_TARGET_BYTES = 3 * 1024 * 1024;

export function chunkWorkspaceUpdate(update: unknown): unknown[] {
  const payload = Buffer.from(JSON.stringify(update));
  if (payload.length <= MAX_WATCH_FRAME_BYTES) return [update];
  if (
    update &&
    typeof update === "object" &&
    "workspace" in update &&
    update.workspace &&
    typeof update.workspace === "object"
  ) {
    const ws = update.workspace as { topic?: unknown; value?: unknown };
    if (ws.topic === "facts" && ws.value && typeof ws.value === "object") {
      const val = ws.value as { changed?: unknown[]; removed?: unknown[] };
      if (Array.isArray(val.changed) && val.changed.length > 1) {
        const frames: unknown[] = [];
        let batch: unknown[] = [];
        let removed = Array.isArray(val.removed) ? val.removed : [];
        let size = Buffer.byteLength(
          JSON.stringify({ workspace: { topic: "facts", value: { changed: [], removed } } }),
        );
        for (const entry of val.changed) {
          const entrySize = Buffer.byteLength(JSON.stringify(entry)) + 1;
          if (batch.length > 0 && size + entrySize > FACTS_CHUNK_TARGET_BYTES) {
            frames.push({ workspace: { topic: "facts", value: { changed: batch, removed } } });
            batch = [];
            removed = [];
            size = Buffer.byteLength(
              JSON.stringify({
                workspace: { topic: "facts", value: { changed: [], removed: [] } },
              }),
            );
          }
          batch.push(entry);
          size += entrySize;
        }
        if (batch.length > 0 || removed.length > 0) {
          frames.push({ workspace: { topic: "facts", value: { changed: batch, removed } } });
        }
        return frames;
      }
    }
  }
  return [update];
}

async function sendUpdate(update: unknown): Promise<void> {
  for (const frame of chunkWorkspaceUpdate(update)) {
    const payload = Buffer.from(JSON.stringify(frame));
    if (payload.length > MAX_WATCH_FRAME_BYTES) throw new Error("subscription frame too large");
    const bytes = gzipSync(payload, { level: 1 });
    const size = Buffer.alloc(4);
    size.writeUInt32BE(bytes.length);
    if (!process.stdout.write(Buffer.concat([size, bytes]))) await once(process.stdout, "drain");
  }
}

export function catalogUpdate(now: Catalog, base: string, previous?: Catalog) {
  const stamp = catalogStamp(now);
  const header = { stamp, revision: now.revision, now_ms: now.now_ms };
  if (stamp === base) return previous ? undefined : { ...header, base, changed: [] };
  if (!previous) return { ...header, changed: now.sessions };
  const old = new Map(previous.sessions.map((r) => [r.id, JSON.stringify(r)]));
  const changed = now.sessions.filter((r) => old.get(r.id) !== JSON.stringify(r));
  // Only include the ordered ID list for insertions, removals and moves.
  const reordered =
    previous.sessions.length !== now.sessions.length ||
    now.sessions.some((r, i) => previous.sessions[i]?.id !== r.id);
  return { ...header, base, changed, order: reordered ? now.sessions.map((r) => r.id) : undefined };
}

/** One subscriber on the authenticated command stream. Observe the directory
 * before the handshake so atomic renames and updates during connect are seen. */
export async function watchCatalog(known: string, terminalPath?: string): Promise<void> {
  let base = known,
    previous: Catalog | undefined;
  let dirty = true,
    closed = false,
    wake: (() => void) | undefined;
  const notify = () => {
    dirty = true;
    wake?.();
  };
  const close = () => {
    closed = true;
    wake?.();
  };
  const sample = terminalPath ? workspaceSampler(terminalPath) : undefined;
  let interest: WorkspaceInterest = {};
  let terminalTimer: ReturnType<typeof setTimeout> | undefined;
  let readingTerminal = false;
  let lastScreen: string | undefined;
  const readTerminal = async () => {
    const target = interest.terminal;
    if (closed || !target || !terminalPath) return;
    const start = performance.now();
    readingTerminal = true;
    try {
      const value = await terminalSnapshot(terminalPath, target).catch(() => undefined);
      if (closed || !value || interest.terminal?.token !== target.token) return;
      const stamp = JSON.stringify(value);
      if (lastScreen !== stamp) {
        await sendUpdate({ workspace: { topic: "terminal", value } });
        lastScreen = stamp;
      }
    } finally {
      readingTerminal = false;
      scheduleTerminal(
        interest.terminal?.token === target.token
          ? Math.max(500, 2_000 - (performance.now() - start))
          : 0,
      );
    }
  };
  const scheduleTerminal = (ms: number) => {
    clearTimeout(terminalTimer);
    if (!closed && interest.terminal && !readingTerminal) {
      terminalTimer = setTimeout(() => void readTerminal().catch(close), ms);
    }
  };
  let pending: { catalog: Catalog; interest: WorkspaceInterest } | undefined;
  let sampling = false;
  const refreshWorkspace = async () => {
    if (!sample || sampling) return;
    sampling = true;
    try {
      while (pending && !closed) {
        const request = pending;
        pending = undefined;
        for (const workspace of await sample(request.catalog, request.interest)) {
          if (closed) break;
          await sendUpdate(workspace);
        }
      }
    } finally {
      sampling = false;
    }
  };
  const watcher = watch(catalogRoot(), (_, file) => {
    // Bun may coalesce the two sides of an atomic rename into the temporary name.
    if (
      !file ||
      file === "sessions.json" ||
      file.startsWith("sessions.json.") ||
      file === "deleted-sessions"
    )
      notify();
  });
  watcher.on("error", close);
  watcher.on("close", close);
  if (sample) {
    void (async () => {
      try {
        for await (const line of lines(Bun.stdin.stream(), 4096)) {
          const request = JSON.parse(line.toString());
          const previousTerminal = interest.terminal?.token;
          const terminal = request?.terminal;
          const swarm = request?.swarm;
          interest = {
            resources: request?.resources === true,
            ...(typeof request?.history === "string" && request.history.length <= 128
              ? { history: request.history }
              : {}),
            ...(request?.history_receipts && typeof request.history_receipts === "object"
              ? {
                  history_receipts: { cursor: parseHistoryCursor(request.history_receipts.cursor) },
                }
              : {}),
            ...(Number.isSafeInteger(terminal?.token) &&
            typeof terminal.pane === "string" &&
            typeof terminal.agent === "string"
              ? { terminal }
              : {}),
            ...(Number.isSafeInteger(swarm?.token) &&
            typeof swarm.session === "string" &&
            swarm.session.length <= 128
              ? {
                  swarm: {
                    token: swarm.token,
                    session: swarm.session,
                    expanded: swarm.expanded === true,
                  },
                }
              : {}),
          };
          if (interest.terminal?.token !== previousTerminal) scheduleTerminal(0);
          notify();
        }
      } finally {
        close();
      }
    })().catch(close);
  } else {
    process.stdin.once("end", close).resume();
  }
  // Filesystems can drop notifications. This check never sends unchanged rows.
  const check = setInterval(notify, sample ? 4_000 : 30_000);
  try {
    while (!closed) {
      if (!dirty)
        await new Promise<void>((resolve) => {
          wake = resolve;
        });
      if (closed) break;
      dirty = false;
      const current = await catalogRead();
      const update = catalogUpdate(current, base, previous);
      if (update) {
        await sendUpdate(update);
        previous = current;
        base = update.stamp;
      }
      if (sample) {
        pending = { catalog: current, interest };
        void refreshWorkspace().catch(close);
      }
    }
  } finally {
    clearInterval(check);
    clearTimeout(terminalTimer);
    watcher.close();
    process.stdin.off("end", close).pause();
  }
}
