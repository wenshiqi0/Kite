import { unlinkSync } from "node:fs";
import { isAbsolute, join } from "node:path";
import { check, type ObjectValue, object, type SessionRecord } from "@kite/protocol";
import { locked, readJson, same, startTicks, tryLock } from "@kite/runtime";
import { probeSocket, requirePrivateSocket } from "@kite/runtime/socket";
import { catalogRead, registryKey, stateDir } from "./catalog";
import { isValidOwnerHandle } from "./terminal-backend";

function ownerExited(pid: number, ticks: string): boolean {
  const current = startTicks(pid);
  if (current !== undefined) return current !== ticks;
  // A missing process snapshot can also mean access was denied. Signal 0 only probes.
  try {
    process.kill(pid, 0);
    return false;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ESRCH") return true;
    throw new Error("cannot verify retired Codex owner process", { cause: error });
  }
}

async function socketClosed(path: string): Promise<boolean> {
  try {
    requirePrivateSocket(path);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return true;
    throw new Error("cannot verify retired Codex owner socket", { cause: error });
  }
  const state = await probeSocket(path);
  check(state !== "unknown", "cannot verify retired Codex owner socket");
  return state === "closed";
}

/** Use the old lease only to retire an abandoned registration, never to address a terminal. */
export async function pruneRetiredOwner(
  pane: string,
  mode: "maintenance" | "session",
): Promise<boolean> {
  // A Core address such as hc:p1 also matches the historical pane syntax.
  if (isValidOwnerHandle(pane) || !/^[A-Za-z0-9_-]+:p\d+$/.test(pane)) return false;
  const base = join(stateDir(), registryKey(pane));
  const path = `${base}.json`;
  const prune = async () => {
    let saved: ObjectValue;
    try {
      saved = object(readJson(path));
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return false;
      throw new Error("cannot verify retired Codex owner registration", { cause: error });
    }
    const { pid, start_ticks: ticks, socket } = saved;
    check(
      saved.protocol === 1 &&
        saved.pane === pane &&
        typeof pid === "number" &&
        Number.isInteger(pid) &&
        pid > 1 &&
        pid <= 0x7fffffff &&
        typeof ticks === "string" &&
        /^[1-9]\d*$/.test(ticks) &&
        typeof socket === "string" &&
        isAbsolute(socket) &&
        !socket.includes("\0"),
      "invalid retired Codex owner registration",
    );
    if (!ownerExited(pid, ticks) || !(await socketClosed(socket))) return false;
    // Recheck the registration after the asynchronous probe before unlinking it.
    if (!same(saved, readJson(path))) return false;
    unlinkSync(path);
    return true;
  };
  const lock = `${base}.lock`;
  if (mode === "session") return locked(lock, prune, 2000);
  const unlock = tryLock(lock);
  if (!unlock) return false;
  try {
    return await prune();
  } finally {
    unlock();
  }
}

/** Call under the session lock. A fresh catalog read drops the now-detached binding. */
export async function sessionForUpdate(id: string): Promise<SessionRecord | undefined> {
  const read = async () => (await catalogRead()).sessions.find((row) => row.id === id);
  const record = await read();
  if (record?.provider !== "codex" || !record.pane_id || isValidOwnerHandle(record.pane_id)) {
    return record;
  }
  await pruneRetiredOwner(record.pane_id, "session");
  const current = await read();
  check(
    !current?.pane_id,
    "release the original backend owner before reopening, archiving or deleting this session",
  );
  check(
    current?.provider === record.provider && same(current.reference, record.reference),
    "session identity changed during owner cleanup",
  );
  return current;
}
