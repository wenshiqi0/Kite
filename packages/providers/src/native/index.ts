import type { ManagedProvider, NativeAdapter, NativeOptions } from "@kite/protocol";
import { Antigravity } from "./antigravity";
import { Dsh } from "./dsh";
import { Pi } from "./pi";
import { Ply } from "./ply";
export async function connectNative(
  provider: ManagedProvider,
  options: NativeOptions,
  checkModels: () => Promise<void>,
  signal?: AbortSignal,
): Promise<NativeAdapter> {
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
  if (!signal) return init;
  if (signal.aborted) {
    adapter.close();
    throw new Error("harness connection aborted");
  }
  const onAbort = () => adapter.close();
  signal.addEventListener("abort", onAbort, { once: true });
  try {
    const connected = await init;
    if (signal.aborted) {
      connected.close();
      throw new Error("harness connection aborted");
    }
    return connected;
  } finally {
    signal.removeEventListener("abort", onAbort);
  }
}
