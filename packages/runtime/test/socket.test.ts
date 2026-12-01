import { expect, test } from "bun:test";
import { chmodSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { listening, requirePrivateSocket } from "../src/socket";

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
