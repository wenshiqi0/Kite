import { once } from "node:events";
import { watch } from "node:fs";
import { gzipSync } from "node:zlib";
import type { Catalog } from "@kite/protocol";
import { sha256 } from "@kite/runtime";
import { catalogRead, catalogRoot } from "./catalog";

// Same byte sequence as the conditional read, excluding the volatile clock.
function stampOf(catalog: Catalog): string {
  const { version, revision, sessions } = catalog;
  return sha256(JSON.stringify({ version, revision, sessions }).slice(0, -1));
}

export function catalogUpdate(now: Catalog, base: string, previous?: Catalog) {
  const stamp = stampOf(now);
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
export async function watchCatalog(known: string): Promise<void> {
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
  process.stdin.once("end", close).resume();
  // Filesystems can drop notifications. This check never sends unchanged rows.
  const check = setInterval(notify, 30_000);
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
      if (!update) continue;
      const bytes = gzipSync(JSON.stringify(update), { level: 1 });
      const size = Buffer.alloc(4);
      size.writeUInt32BE(bytes.length);
      if (!process.stdout.write(Buffer.concat([size, bytes]))) await once(process.stdout, "drain");
      previous = current;
      base = update.stamp;
    }
  } finally {
    clearInterval(check);
    watcher.close();
    process.stdin.off("end", close).pause();
  }
}
