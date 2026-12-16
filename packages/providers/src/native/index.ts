import type { ManagedProvider, NativeAdapter, NativeOptions } from "@kite/protocol";
import { type AdapterChildHandle, waitForChildGroupExit } from "./acp";
import { Antigravity } from "./antigravity";
import { Dsh } from "./dsh";
import { Pi } from "./pi";
import { Ply } from "./ply";

const CHILD_EXIT_WAIT_MS = 1500;
const CHILD_SIGKILL_WAIT_MS = 500;

interface AdapterChildEntry {
  child: AdapterChildHandle;
  hasOwnProcessGroup: boolean;
  onCleaned?: () => void;
}

function adapterChildEntries(adapter: NativeAdapter | undefined): AdapterChildEntry[] {
  if (!adapter || typeof adapter !== "object") return [];
  const candidate = adapter as {
    child?: AdapterChildHandle;
    rpc?: { child?: AdapterChildHandle };
    dyingRpcs?: Set<{ child?: AdapterChildHandle }>;
  };
  const seen = new Set<AdapterChildHandle>();
  const entries: AdapterChildEntry[] = [];
  const add = (child: AdapterChildHandle | undefined, fromRpc: boolean, onCleaned?: () => void) => {
    if (!child || seen.has(child)) return;
    seen.add(child);
    const pid = child.pid;
    const hasOwnProcessGroup =
      process.platform !== "win32" &&
      typeof pid === "number" &&
      Number.isSafeInteger(pid) &&
      pid > 1 &&
      pid !== process.pid &&
      (fromRpc ||
        adapter instanceof Antigravity ||
        adapter instanceof Dsh ||
        adapter instanceof Pi ||
        adapter instanceof Ply ||
        candidate.child !== undefined);
    entries.push({ child, hasOwnProcessGroup, ...(onCleaned ? { onCleaned } : {}) });
  };

  add(candidate.child ?? candidate.rpc?.child, candidate.rpc !== undefined);
  if (candidate.dyingRpcs) {
    for (const dying of candidate.dyingRpcs) {
      add(dying.child, true, () => candidate.dyingRpcs?.delete(dying));
    }
  }
  return entries;
}

export async function waitForAdapterExit(
  adapter: NativeAdapter | undefined,
  signal?: AbortSignal,
  graceMs = CHILD_EXIT_WAIT_MS,
  sigkillWaitMs = CHILD_SIGKILL_WAIT_MS,
): Promise<void> {
  const entries = adapterChildEntries(adapter);
  if (!entries.length) return;
  const waitGraceMs = Math.max(0, graceMs);
  const waitKillMs = Math.max(0, sigkillWaitMs);
  const graceDeadline = performance.now() + waitGraceMs;
  await Promise.all(
    entries.map(async (entry) => {
      const remainingGrace = Math.max(0, graceDeadline - performance.now());
      const cleaned = await waitForChildGroupExit(
        entry.child,
        entry.hasOwnProcessGroup,
        signal,
        remainingGrace,
        waitKillMs,
      );
      if (cleaned) entry.onCleaned?.();
    }),
  );
}

export async function connectNative(
  provider: ManagedProvider,
  options: NativeOptions,
  checkModels: () => Promise<void>,
  signal?: AbortSignal,
): Promise<NativeAdapter> {
  if (signal?.aborted) {
    throw new Error("harness connection aborted");
  }
  let adapter: NativeAdapter;
  let init: Promise<NativeAdapter>;
  switch (provider) {
    case "dsh": {
      const dsh = new Dsh(options);
      adapter = dsh;
      init = dsh.initialize(checkModels);
      break;
    }
    case "ply": {
      const ply = new Ply(options);
      adapter = ply;
      init = ply.initialize(checkModels);
      break;
    }
    case "antigravity": {
      const agy = new Antigravity(options);
      adapter = agy;
      init = agy.initialize();
      break;
    }
    case "pi": {
      const pi = new Pi(options);
      adapter = pi;
      init = pi.initialize();
      break;
    }
  }
  if (signal?.aborted) {
    adapter.close();
    void init.catch(() => {});
    await waitForAdapterExit(adapter);
    throw new Error("harness connection aborted");
  }
  const onAbort = signal ? () => adapter.close() : undefined;
  if (signal && onAbort) signal.addEventListener("abort", onAbort, { once: true });
  try {
    const connected = await init;
    if (signal?.aborted) {
      connected.close();
      await waitForAdapterExit(connected);
      throw new Error("harness connection aborted");
    }
    return connected;
  } catch (error) {
    adapter.close();
    await waitForAdapterExit(adapter);
    throw error;
  } finally {
    if (signal && onAbort) signal.removeEventListener("abort", onAbort);
  }
}
