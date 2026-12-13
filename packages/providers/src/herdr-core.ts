import { readFileSync } from "node:fs";
import { array, check, type ObjectValue, object, optionalString } from "@kite/protocol";
import { processArgv, run } from "@kite/runtime";

// Some Linux programs (including Codex) restrict /proc/<pid>/cwd. Core
// then omits foreground entirely. Resolve the group from our own PTY and
// require a matching session, controlling device, uid and process birth time.
export function localForeground(terminal: ObjectValue): ObjectValue | undefined {
  if (process.platform !== "linux" || !terminal.labels || !object(terminal.labels).kite_record)
    return;
  const shell = Number(terminal.pid);
  if (!Number.isSafeInteger(shell) || shell <= 1) return;
  const read = (pid: number) => {
    const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
    const fields = stat.slice(stat.lastIndexOf(") ") + 2).split(/\s+/);
    const uid = readFileSync(`/proc/${pid}/status`, "utf8").match(/^Uid:\s+(\d+)/m)?.[1];
    if (!uid || Number(uid) !== process.getuid?.() || fields[0] === "Z")
      throw new Error("unknown PTY owner");
    return {
      group: Number(fields[2]),
      session: Number(fields[3]),
      tty: Number(fields[4]),
      foreground: Number(fields[5]),
      ticks: fields[19],
      name: stat.slice(stat.indexOf("(") + 1, stat.lastIndexOf(") ")),
    };
  };
  try {
    const parent = read(shell);
    const pid = parent.foreground;
    if (parent.group !== shell || parent.session !== shell || !parent.tty || !(pid > 1)) return;
    const fg = read(pid);
    if (fg.group !== pid || fg.session !== shell || fg.tty !== parent.tty || fg.foreground !== pid)
      return;
    const argv = processArgv(pid);
    const after = read(shell);
    if (
      !fg.ticks ||
      fg.ticks !== read(pid).ticks ||
      parent.ticks !== after.ticks ||
      after.foreground !== pid
    )
      return;
    return { pid, name: fg.name, argv };
  } catch {
    return;
  }
}

// The core's plain OpenRPC protocol is line-delimited. No retry on lost replies:
// sends and keys are non-idempotent. The caller owns the method allowlist.
export async function hcRequest(
  binary: string,
  method: string,
  params: ObjectValue,
): Promise<ObjectValue> {
  const id = crypto.randomUUID();
  const reply = await run([binary, "connect"], {
    timeout: 10000,
    input: `${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`,
    allowFailure: true,
  });
  if (
    reply.code === 2 &&
    !reply.stdout.length &&
    /unrecognized subcommand|unknown command/i.test(reply.stderr.toString())
  ) {
    throw new UnsupportedConnect();
  }
  check(reply.code === 0, "Core connection failed");
  const message = object(JSON.parse(reply.stdout.toString()));
  check(message.jsonrpc === "2.0" && message.id === id, "Core response identity mismatch");
  if (message.error) {
    const error = object(message.error);
    const kind = optionalString(object(error.data ?? {}).kind);
    throw new Error(kind || "Core request failed");
  }
  return object(message.result);
}
class UnsupportedConnect extends Error {}

// Older CLIs lack connect. Preserve every row and bound concurrent lookups,
// not the number of visible terminals. Never downgrade on a partial RPC reply.
export async function hcInventory(binary: string): Promise<ObjectValue[]> {
  try {
    const result = await hcRequest(binary, "terminal.list", {});
    return array(result.terminals).map(object);
  } catch (err) {
    if (!(err instanceof UnsupportedConnect)) throw err;
  }
  const out = await run([binary, "ls", "--json"]);
  const payload = JSON.parse(out.stdout.toString());
  const rows = array(Array.isArray(payload) ? payload : object(payload).terminals).map(object);
  for (let offset = 0; offset < rows.length; offset += 4) {
    await Promise.all(
      rows.slice(offset, offset + 4).map(async (row) => {
        const address = optionalString(row.address || row.id || row.terminal_id);
        if (row.state === "finished" || !/^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$/.test(address)) return;
        const get = await run([binary, "get", address, "--json"], {
          timeout: 3000,
          allowFailure: true,
        });
        if (get.code === 3) {
          row.state = "finished";
          return;
        }
        check(get.code === 0, "Core terminal detail unavailable");
        Object.assign(row, object(JSON.parse(get.stdout.toString())));
      }),
    );
  }
  return rows;
}
