import { join } from "node:path";
import type { ClientRpcOptions, RpcClient } from "@kite/runtime/rpc";
import { unixSocketRpc } from "@kite/runtime/socket";
import { observeCodexProxyLine, type Registry, readRegistry } from "./codex";
import { harnessDirectory } from "./harness";
import { websocketRpc } from "./websocket";

export type PaneEndpoint =
  | { kind: "harness"; pane: string; thread: string; socket: string }
  | { kind: "codex"; pane: string; socket: string; owner: Registry };

/** Resolve any Kite pane handle to its canonical local transport endpoint. */
export function resolvePaneEndpoint(pane: string): PaneEndpoint {
  if (pane.startsWith("kite-harness-")) {
    const thread = pane.slice("kite-harness-".length);
    return {
      kind: "harness",
      pane,
      thread,
      socket: join(harnessDirectory(thread), "owner.sock"),
    };
  }
  const owner = readRegistry(pane);
  return { kind: "codex", pane, socket: owner.socket, owner };
}

/** Connect in-process to any Kite pane owner (NDJSON Unix socket for harnesses, Unix WS for Codex). */
export function connectPaneRpc(pane: string, options?: ClientRpcOptions): RpcClient {
  const endpoint = resolvePaneEndpoint(pane);
  if (endpoint.kind === "harness") {
    return unixSocketRpc(endpoint.socket, options);
  }
  const onWrite = options?.onWrite;
  return websocketRpc(endpoint.socket, {
    ...options,
    onWrite: (line) => {
      observeCodexProxyLine(pane, line);
      onWrite?.(line);
    },
  });
}
