import { check, object, type StandaloneDefaults, standaloneDefaults } from "@kite/protocol";
import type { SessionCaller } from "@kite/providers/acp-caller";
import { requirePrivateSocket, socketRequest } from "@kite/runtime/socket";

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
  return reply.result === null ? {} : standaloneDefaults(reply.result);
}
