import type { ManagedProvider, NativeAdapter, NativeOptions } from "@kite/protocol";
import { Antigravity } from "./antigravity";
import { Dsh } from "./dsh";
import { Pi } from "./pi";
import { Ply } from "./ply";
export function connectNative(
  provider: ManagedProvider,
  options: NativeOptions,
  checkModels: () => Promise<void>,
): Promise<NativeAdapter> {
  switch (provider) {
    case "dsh":
      return new Dsh(options).initialize(checkModels);
    case "ply":
      return new Ply(options).initialize(checkModels);
    case "antigravity":
      return new Antigravity(options).initialize();
    case "pi":
      return new Pi(options).initialize();
  }
}
