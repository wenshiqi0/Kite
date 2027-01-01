import { existsSync } from "node:fs";
import { hostname } from "node:os";
import { join } from "node:path";
import {
  check,
  isManagedProvider,
  object,
  SESSION_ID,
  type SessionParent,
  type SessionRecord,
  sessionParent,
  UUID,
} from "@kite/protocol";
import { readJson } from "@kite/runtime";
import { optionalObject } from "@kite/runtime/socket";
import { catalogRead } from "./catalog";
import {
  backendRpc,
  codexConfigApprovalPolicy,
  codexMcpThread,
  readCodexTurnApprovalPolicy,
  readRegistry,
  registryPath,
  verifyCodexMcpOwner,
} from "./codex";
import { harnessDirectory } from "./harness";

async function inspectLiveAutoPermission(caller: SessionRecord): Promise<boolean | undefined> {
  if (
    isManagedProvider(caller.provider) &&
    caller.reference?.source === "kite:harness" &&
    caller.reference.kind === "id"
  ) {
    try {
      const dir = harnessDirectory(caller.reference.value);
      const statePath = join(dir, "state.json");
      if (existsSync(statePath)) {
        const state = object(readJson(statePath));
        const settings = optionalObject(state.session_settings);
        if (
          (caller.provider === "antigravity" || caller.provider === "pi") &&
          typeof settings.tool_permission === "string"
        ) {
          return settings.tool_permission === "turbo";
        }
        if (caller.provider === "ply" && typeof settings.approval_mode === "string") {
          return settings.approval_mode === "bypass" || settings.approval_mode === "auto";
        }
      }
      if (caller.provider === "antigravity" || caller.provider === "pi") {
        const nativePath = join(dir, "native.json");
        if (existsSync(nativePath)) {
          const saved = object(readJson(nativePath));
          if (typeof saved.toolPermission === "string") {
            return saved.toolPermission === "turbo";
          }
        }
      }
    } catch {
      return false;
    }
    return undefined;
  }
  if (caller.provider === "codex" && caller.reference?.kind === "id") {
    const threadId = caller.reference.value;
    if (!UUID.test(threadId)) return false;
    let turnOverride: string | undefined;
    try {
      turnOverride = readCodexTurnApprovalPolicy(caller.pane_id, threadId);
    } catch {
      return false;
    }
    if (turnOverride !== undefined) return turnOverride === "never";
    if (caller.delegation?.policy === "auto" || caller.delegation?.policy === "isolated_auto") {
      return true;
    }
    if (caller.pane_id && existsSync(registryPath(caller.pane_id))) {
      try {
        readRegistry(caller.pane_id);
        const config = optionalObject(
          object(await backendRpc(caller.pane_id, "config/read", {}, 2000)).config,
        );
        if (typeof config.approval_policy === "string") {
          return config.approval_policy === "never";
        }
      } catch {
        /* fall back to host Codex config when app-server is unreachable */
      }
    }
    return codexConfigApprovalPolicy() === "never";
  }
  return undefined;
}

async function callerPolicy(
  caller: SessionRecord,
): Promise<"strict" | "auto" | "human_in_the_loop"> {
  if (caller.delegation?.policy === "strict") return "strict";
  const live = await inspectLiveAutoPermission(caller);
  const inherited =
    caller.delegation?.policy === "auto" || caller.delegation?.policy === "isolated_auto";
  return (live ?? inherited) ? "auto" : "human_in_the_loop";
}

export interface SessionCaller {
  readonly identity: SessionParent;
  readonly pane: string | undefined;
  readonly reference: NonNullable<SessionRecord["reference"]>;
  /** Resolve permissions only for creation. Replies need the identity alone. */
  policy(): ReturnType<typeof callerPolicy>;
}

/** All caller-bound operations resolve local evidence on every request.
 * Only an external request without any managed binding may lack a caller.
 * An invalid binding must never fall through to anonymous standalone creation. */
export async function resolveSessionCaller(): Promise<SessionCaller | undefined> {
  const ownerSocket = process.env.KITE_CODEX_MCP_SOCKET;
  const unresolved = "Could not verify the active Kite parent in the local session catalog.";
  const managed = process.env.KITE_SESSION_ID;
  let codex = process.env.CODEX_THREAD_ID;
  check(managed === undefined || (codex === undefined && ownerSocket === undefined), unresolved);
  if (ownerSocket !== undefined) {
    // Codex starts stdio MCP independently of the shell tool. A configured
    // binding must verify or fail before a remote session can be created.
    const loaded = await codexMcpThread(ownerSocket);
    check(codex === undefined || codex === loaded, unresolved);
    codex = loaded;
  }
  if (managed === undefined && codex === undefined) return undefined;
  check(managed === undefined ? UUID.test(codex ?? "") : SESSION_ID.test(managed), unresolved);
  const { sessions } = await catalogRead();
  const matches = sessions.filter(
    (row) =>
      !row.archived &&
      row.reference?.kind === "id" &&
      row.reference.agent === row.provider &&
      (managed === undefined
        ? row.provider === "codex" && row.reference.value === codex
        : isManagedProvider(row.provider) &&
          row.reference.source === "kite:harness" &&
          row.id === managed),
  );
  const caller = matches[0];
  check(matches.length === 1 && caller?.reference, unresolved);
  if (ownerSocket !== undefined) {
    check(caller.pane_id, unresolved);
    verifyCodexMcpOwner(caller.pane_id, ownerSocket);
  }
  const identity = sessionParent({
    machine: process.env.KITE_ACP_MACHINE || hostname(),
    sessionId: caller.id,
    provider: caller.provider,
  });
  return {
    identity,
    pane: caller.pane_id || undefined,
    reference: caller.reference,
    policy: () => callerPolicy(caller),
  };
}
