import { expect, test } from "bun:test";
import { chmodSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { object, type RpcMessage } from "@kite/protocol";
import { listening, requirePrivateSocket, unixSocketRpc } from "../src/socket";

test("private sockets and one owned alias are accepted; public endpoints and alias chains are refused", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-sock-"));
  chmodSync(root, 0o700);
  const path = join(root, "s"),
    alias = join(root, "a"),
    chain = join(root, "b"),
    server = createServer((s) => s.end());
  try {
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(path, resolve);
    });
    chmodSync(path, 0o600);
    symlinkSync("s", alias);
    symlinkSync("a", chain);
    requirePrivateSocket(path);
    requirePrivateSocket(alias);
    expect(await listening(alias)).toBe(true);
    expect(() => requirePrivateSocket(chain)).toThrow("not private");
    chmodSync(path, 0o666);
    expect(() => requirePrivateSocket(alias)).toThrow("not private");
    chmodSync(path, 0o600);
    chmodSync(root, 0o755);
    expect(() => requirePrivateSocket(alias)).toThrow("not private");
    chmodSync(root, 0o700);
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(root, { recursive: true, force: true });
  }
});
test("a stale socket path or regular file is not a live backend", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-stale-")),
    path = join(root, "s");
  try {
    writeFileSync(path, "owned fixture");
    expect(await listening(path)).toBe(false);
    expect(() => requirePrivateSocket(path)).toThrow("not private");
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a managed proxy exits when its owner closes while the client input stays open", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-proxy-close-")),
    path = join(root, "owner.sock"),
    source = join(import.meta.dir, "../src/socket.ts");
  let request = "";
  const server = createServer((socket) => {
    socket.once("data", (data) => {
      request = data.toString();
      socket.end("final response\n");
    });
  });
  try {
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(path, resolve);
    });
    const proxy = Bun.spawn(
      [
        process.execPath,
        "-e",
        `import { bridgeSocket } from ${JSON.stringify(source)}; await bridgeSocket(${JSON.stringify(path)});`,
      ],
      { stdin: "pipe", stdout: "pipe", stderr: "pipe" },
    );
    try {
      proxy.stdin.write("client request\n");
      await proxy.stdin.flush();
      const output = new Response(proxy.stdout).text();
      const exit = await Promise.race([proxy.exited, Bun.sleep(2000).then(() => "still open")]);
      expect(exit).toBe(0);
      expect(await output).toBe("final response\n");
      expect(request).toBe("client request\n");
    } finally {
      if (proxy.exitCode === null) proxy.kill();
      await proxy.exited;
    }
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(root, { recursive: true, force: true });
  }
});

test("unixSocketRpc validates private socket, pipelines NDJSON RPCs, dispatches events, and tears down cleanly", async () => {
  const root = mkdtempSync(join(tmpdir(), "kite-unix-rpc-"));
  chmodSync(root, 0o700);
  const path = join(root, "owner.sock");
  const writtenLines: string[] = [];
  const notifications: RpcMessage[] = [];
  const serverRequests: RpcMessage[] = [];
  let closedCount = 0;
  let activeSocket: import("node:net").Socket | undefined;

  const server = createServer((socket) => {
    activeSocket = socket;
    let buf = "";
    socket.on("data", (chunk) => {
      buf += chunk.toString("utf8");
      for (;;) {
        const nl = buf.indexOf("\n");
        if (nl < 0) break;
        const line = buf.slice(0, nl);
        buf = buf.slice(nl + 1);
        if (!line.trim()) continue;
        const msg = JSON.parse(line) as { id?: number; method?: string; params?: unknown };
        if (msg.method === "initialize" && msg.id !== undefined) {
          socket.write(
            `${JSON.stringify({ id: msg.id, result: { serverInfo: { name: "kite-harness" } } })}\n`,
          );
          socket.write(
            `${JSON.stringify({ method: "thread/status/changed", params: { status: "idle" } })}\n`,
          );
          socket.write(
            `${JSON.stringify({ id: "req-1", method: "item/approval", params: { ok: true } })}\n`,
          );
        } else if (msg.id !== undefined) {
          socket.write(`${JSON.stringify({ id: msg.id, result: { echoed: msg.method } })}\n`);
        }
      }
    });
  });

  try {
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(path, resolve);
    });
    // Reject loose socket permissions fail-closed.
    chmodSync(path, 0o644);
    expect(() => unixSocketRpc(path)).toThrow("backend socket is not private");
    chmodSync(path, 0o600);

    const rpc = unixSocketRpc(path, {
      notification: (msg) => notifications.push(msg),
      request: (msg) => serverRequests.push(msg),
      onWrite: (line) => writtenLines.push(line),
      onClose: () => {
        closedCount += 1;
      },
    });
    expect(rpc.alive()).toBe(true);
    const init = object(await rpc.call("initialize", { clientInfo: { name: "test" } }));
    expect(object(init.serverInfo).name).toBe("kite-harness");

    const [a, b, c] = await Promise.all([
      rpc.call("model/list", {}),
      rpc.call("config/read", {}),
      rpc.call("thread/resume", { threadId: "t1" }),
    ]);
    expect(object(a).echoed).toBe("model/list");
    expect(object(b).echoed).toBe("config/read");
    expect(object(c).echoed).toBe("thread/resume");
    expect(writtenLines).toHaveLength(4);
    expect(notifications).toEqual([
      { method: "thread/status/changed", params: { status: "idle" } },
    ]);
    expect(serverRequests).toEqual([
      { id: "req-1", method: "item/approval", params: { ok: true } },
    ]);

    // Peer EOF transitions alive() to false and invokes onClose exactly once.
    activeSocket?.end();
    for (let i = 0; i < 40 && closedCount === 0; i++) await Bun.sleep(15);
    expect(closedCount).toBe(1);
    expect(rpc.alive()).toBe(false);
    rpc.close();
    expect(closedCount).toBe(1);
    await expect(rpc.call("ping", {})).rejects.toThrow("native runtime is closed");
  } finally {
    await new Promise<void>((resolve) => server.close(() => resolve()));
    rmSync(root, { recursive: true, force: true });
  }
});
