import { boundedString, type ChatProvider, check, isChatProvider, object } from "@kite/protocol";
import type { SessionCaller } from "@kite/providers/acp-caller";
import { requirePrivateSocket, socketRequest } from "@kite/runtime/socket";

interface StandaloneDefaults {
  provider?: ChatProvider;
  model?: string;
  effort?: string;
  policy?: "strict" | "human_in_the_loop" | "auto";
}

function validate(value: unknown): StandaloneDefaults {
  const row = object(value);
  check(
    Object.keys(row).every((key) => ["provider", "model", "effort", "policy"].includes(key)),
    "unknown standalone default",
  );
  const { provider, model, effort, policy } = row;
  check(provider === undefined || isChatProvider(provider), "invalid standalone provider");
  check(provider || (model === undefined && effort === undefined), "select a provider first");
  check(
    policy === undefined ||
      policy === "strict" ||
      policy === "human_in_the_loop" ||
      policy === "auto",
    "invalid standalone permission",
  );
  return {
    ...(provider && { provider }),
    ...(model !== undefined && { model: boundedString(model, 256).trim() }),
    ...(effort !== undefined && { effort: boundedString(effort, 64).trim() }),
    ...(policy && { policy }),
  };
}

// The verified caller identifies a live turn, never a client or host preference.
export async function standaloneParams(caller: SessionCaller): Promise<StandaloneDefaults> {
  const socket = process.env.KITE_ACP_NODE_SOCKET;
  if (!socket || !caller.pane) return {};
  try {
    requirePrivateSocket(socket);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return {};
    throw error;
  }
  const reply = object(
    await socketRequest(socket, {
      method: "standalone-params",
      args: [caller.pane, caller.reference.value],
    }),
  );
  check(reply.ok === true, "could not resolve standalone parameters");
  return reply.result === null ? {} : validate(reply.result);
}
