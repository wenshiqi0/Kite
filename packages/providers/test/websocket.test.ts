import { afterAll, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { createServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { check, object, type RpcMessage, type SessionRecord } from "@kite/protocol";
import { startTicks, syncDirectory, tryLock } from "@kite/runtime";
import { connectBackend } from "../src/acp-backend";
import { catalogRead, catalogRoot, catalogWrite, patchSession } from "../src/catalog";
import {
  codexPermissionsLock,
  observeCodexHumanTurn,
  observeCodexProxyLine,
  readCodexTurnApprovalPolicy,
  registryPath,
} from "../src/codex";
import { websocketProxy, websocketRpc } from "../src/websocket";

const root = mkdtempSync(join(tmpdir(), "kite-ws-test-"));
afterAll(() => rmSync(root, { recursive: true, force: true }));
function frame(opcode: number, body: Buffer, final = true): Buffer {
  const header = Buffer.alloc(body.length < 126 ? 2 : 4);
  header[0] = (final ? 128 : 0) | opcode;
  if (body.length < 126) header[1] = body.length;
  else {
    header[1] = 126;
    header.writeUInt16BE(body.length, 2);
  }
  return Buffer.concat([header, body]);
}
async function peer(
  path: string,
  after: (socket: Socket) => void,
): Promise<ReturnType<typeof createServer>> {
  const server = createServer((socket) => {
    let header = Buffer.alloc(0);
    const handshake = (data: Buffer) => {
      header = Buffer.concat([header, data]);
      if (!header.includes("\r\n\r\n")) return;
      socket.off("data", handshake);
      const key = /Sec-WebSocket-Key: ([^\r]+)/.exec(header.toString())?.[1];
      check(key, "missing client key");
      const accept = createHash("sha1")
        .update(`${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
        .digest("base64");
      socket.write(
        `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`,
      );
      after(socket);
    };
    socket.on("data", handshake);
    socket.on("error", () => {});
  });
  await new Promise<void>((r) => server.listen(path, r));
  return server;
}
test("Unix WebSocket proxy authenticates upgrade and rejoins fragmented JSON", async () => {
  const path = join(root, "valid.sock"),
    source = new ReadableStream<Uint8Array>({ start() {} }),
    rows: Buffer[] = [];
  const server = await peer(path, (s) => {
    s.write(frame(1, Buffer.from('{"result":'), false));
    s.write(frame(9, Buffer.from("ping")));
    s.write(frame(0, Buffer.from('"owned"}')));
    s.write(frame(8, Buffer.alloc(0)));
  });
  try {
    await websocketProxy(path, source, (data) => rows.push(data));
    expect(Buffer.concat(rows).toString()).toBe('{"result":"owned"}\n');
  } finally {
    server.close();
  }
});
test("rejects oversized server frames before allocating their payload", async () => {
  const path = join(root, "oversized.sock"),
    server = await peer(path, (s) => {
      const header = Buffer.alloc(10);
      header[0] = 0x81;
      header[1] = 127;
      header.writeBigUInt64BE(4000000n, 2);
      s.write(header);
    });
  try {
    await expect(
      websocketProxy(path, new ReadableStream<Uint8Array>({ start() {} })),
    ).rejects.toThrow("oversized");
  } finally {
    server.close();
  }
});
test("rejects line breaks inside a JSONL message", async () => {
  const path = join(root, "newline.sock"),
    server = await peer(path, (s) => s.write(frame(1, Buffer.from('{\n"owned":true}'))));
  try {
    await expect(
      websocketProxy(path, new ReadableStream<Uint8Array>({ start() {} })),
    ).rejects.toThrow("JSONL");
  } finally {
    server.close();
  }
});

test("websocketProxy exits cleanly when upstream closes while stdin stays open and flushes large output", async () => {
  const path = join(root, "close-stdin-open.sock"),
    sourceModule = join(import.meta.dir, "../src/websocket.ts"),
    largePayload = JSON.stringify({ data: "x".repeat(256 * 1024) });
  let receivedClientFrame = false;
  const server = await peer(path, (s) => {
    s.once("data", () => {
      receivedClientFrame = true;
      const body = Buffer.from(largePayload);
      const header = Buffer.alloc(10);
      header[0] = 0x81;
      header[1] = 127;
      header.writeBigUInt64BE(BigInt(body.length), 2);
      s.write(Buffer.concat([header, body]));
      s.write(frame(8, Buffer.alloc(0)));
    });
  });
  try {
    const child = Bun.spawn(
      [
        process.execPath,
        "-e",
        `import { websocketProxy } from ${JSON.stringify(sourceModule)}; await websocketProxy(${JSON.stringify(path)});`,
      ],
      { stdin: "pipe", stdout: "pipe", stderr: "pipe" },
    );
    try {
      child.stdin.write('{"method":"ping"}\n');
      await child.stdin.flush();
      // Keep child.stdin intentionally open and delay stdout reading to exercise backpressure.
      await Bun.sleep(50);
      const stdoutPromise = new Response(child.stdout).text();
      const stderrPromise = new Response(child.stderr).text();
      const exit = await Promise.race([child.exited, Bun.sleep(2000).then(() => "still open")]);
      expect(exit).toBe(0);
      expect(await stderrPromise).toBe("");
      expect(await stdoutPromise).toBe(`${largePayload}\n`);
      expect(receivedClientFrame).toBe(true);
    } finally {
      if (child.exitCode === null) child.kill();
      await child.exited;
    }
  } finally {
    server.close();
  }
});

test("websocketProxy exits promptly when upstream drops abruptly while stdin stays open", async () => {
  const path = join(root, "abrupt-close.sock"),
    sourceModule = join(import.meta.dir, "../src/websocket.ts");
  const server = await peer(path, (s) => {
    s.write(frame(1, Buffer.from('{"event":"before-drop"}')));
    s.end();
  });
  try {
    const child = Bun.spawn(
      [
        process.execPath,
        "-e",
        `import { websocketProxy } from ${JSON.stringify(sourceModule)}; await websocketProxy(${JSON.stringify(path)});`,
      ],
      { stdin: "pipe", stdout: "pipe", stderr: "pipe" },
    );
    try {
      const stdoutPromise = new Response(child.stdout).text();
      const stderrPromise = new Response(child.stderr).text();
      const exit = await Promise.race([child.exited, Bun.sleep(2000).then(() => "still open")]);
      expect(exit).not.toBe("still open");
      expect(exit).not.toBe(0);
      expect(await stdoutPromise).toBe('{"event":"before-drop"}\n');
      expect(await stderrPromise).toContain("backend disconnected");
    } finally {
      if (child.exitCode === null) child.kill();
      await child.exited;
    }
  } finally {
    server.close();
  }
});

test("websocketRpc pipelines concurrent requests, observes writes, dispatches notifications, and invokes onClose", async () => {
  const path = join(root, "rpc-client.sock");
  const seenMethods: string[] = [];
  const writtenLines: string[] = [];
  const notifications: RpcMessage[] = [];
  let closedCount = 0;

  const server = Bun.serve({
    unix: path,
    fetch(req, srv) {
      if (srv.upgrade(req)) return;
      return new Response("upgrade required", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw)) as { id?: string; method?: string; params?: unknown };
        if (msg.method) seenMethods.push(msg.method);
        if (msg.method === "initialize") {
          ws.send(JSON.stringify({ id: msg.id, result: { userAgent: "fake-codex" } }));
          ws.send(JSON.stringify({ method: "server/notice", params: { ok: true } }));
        } else if (msg.id) {
          ws.send(JSON.stringify({ id: msg.id, result: { echoed: msg.method } }));
        }
      },
    },
  });
  chmodSync(path, 0o600);
  try {
    const rpc = websocketRpc(path, {
      notification: (message) => notifications.push(message),
      onWrite: (line) => writtenLines.push(line),
      onClose: () => {
        closedCount += 1;
      },
    });
    const init = object(await rpc.call("initialize", { clientInfo: { name: "test" } }));
    expect(init.userAgent).toBe("fake-codex");
    const [a, b, c] = await Promise.all([
      rpc.call("model/list", {}),
      rpc.call("config/read", {}),
      rpc.call("thread/read", { threadId: "t1" }),
    ]);
    expect(object(a).echoed).toBe("model/list");
    expect(object(b).echoed).toBe("config/read");
    expect(object(c).echoed).toBe("thread/read");
    expect(seenMethods).toEqual(["initialize", "model/list", "config/read", "thread/read"]);
    expect(writtenLines).toHaveLength(4);
    expect(notifications).toEqual([{ method: "server/notice", params: { ok: true } }]);
    rpc.close();
    expect(closedCount).toBe(1);
    // Closing twice is idempotent.
    rpc.close();
    expect(closedCount).toBe(1);
  } finally {
    server.stop(true);
  }
});

test("connectBackend connects directly to Codex app-server over WebSocket, pipelines reads, and tracks approvalPolicy", async () => {
  const saved = {
    HOME: process.env.HOME,
    CODEX_HOME: process.env.CODEX_HOME,
    PATH: process.env.PATH,
    KITE_AGENT_RESOURCE_CONTROL: process.env.KITE_AGENT_RESOURCE_CONTROL,
  };
  const dir = mkdtempSync(join(root, "acp-direct-"));
  const binDir = join(dir, "bin");
  const codexHome = join(dir, ".codex");
  const thread = "55555555-6666-4777-8888-999999999999";
  const rollout = join(codexHome, "sessions", "2026", "12", "19", `rollout-2026-${thread}.jsonl`);
  mkdirSync(binDir, { recursive: true });
  mkdirSync(join(codexHome, "sessions", "2026", "12", "19"), { recursive: true });
  writeFileSync(rollout, "{}\n");
  writeFileSync(join(binDir, "codex"), "#!/bin/sh\nexit 0\n", { mode: 0o700 });
  process.env.HOME = dir;
  process.env.CODEX_HOME = codexHome;
  process.env.PATH = `${binDir}:${saved.PATH ?? ""}`;
  process.env.KITE_AGENT_RESOURCE_CONTROL = "0";

  const socketPath = join(dir, "codex-owner.sock");
  // Hold replies for kite-acp's 3-request init wave until ALL 3 are concurrently in flight.
  // If connectBackend ever regresses to serial execution, the bounded timer fails the wave.
  const acpSockets = new WeakSet<object>();
  const waveMethods = new Set<string>();
  const pendingWave: Array<{
    ws: { send(data: string): void };
    id: number;
    reply: unknown;
  }> = [];
  let waveTimer: ReturnType<typeof setTimeout> | undefined;
  let sawConcurrentWave = false;
  let serverTurnStarts = 0;
  let activeWs: { close(): void } | undefined;

  const server = Bun.serve({
    unix: socketPath,
    fetch(req, srv) {
      if (srv.upgrade(req)) return;
      return new Response("upgrade required", { status: 426 });
    },
    websocket: {
      open(ws) {
        activeWs = ws;
      },
      message(ws, raw) {
        const msg = JSON.parse(String(raw)) as {
          id?: number;
          method?: string;
          params?: { clientInfo?: { name?: string } };
        };
        if (!msg.id) return;
        if (msg.method === "initialize") {
          if (msg.params?.clientInfo?.name === "kite-acp") {
            acpSockets.add(ws);
            activeWs = ws;
          }
          ws.send(JSON.stringify({ id: msg.id, result: { userAgent: "fake-codex" } }));
          return;
        }
        if (
          msg.method === "model/list" ||
          msg.method === "config/read" ||
          msg.method === "thread/read"
        ) {
          const reply =
            msg.method === "model/list"
              ? {
                  data: [
                    {
                      model: "gpt-5.4",
                      displayName: "GPT-5.4",
                      isDefault: true,
                      defaultReasoningEffort: "high",
                      supportedReasoningEfforts: [{ reasoningEffort: "high" }],
                    },
                  ],
                  nextCursor: null,
                }
              : msg.method === "config/read"
                ? { config: { model: "gpt-5.4", model_reasoning_effort: "high" } }
                : { thread: { id: thread, path: rollout, status: { type: "idle" } } };
          if (!acpSockets.has(ws)) {
            ws.send(JSON.stringify({ id: msg.id, result: reply }));
            return;
          }
          waveMethods.add(msg.method);
          pendingWave.push({ ws, id: msg.id, reply });
          if (waveMethods.size === 3) {
            if (waveTimer) clearTimeout(waveTimer);
            sawConcurrentWave = true;
            for (const entry of pendingWave.splice(0)) {
              entry.ws.send(JSON.stringify({ id: entry.id, result: entry.reply }));
            }
          } else if (!waveTimer) {
            waveTimer = setTimeout(() => {
              for (const entry of pendingWave.splice(0)) {
                entry.ws.send(
                  JSON.stringify({
                    id: entry.id,
                    error: { code: -32000, message: "expected concurrent 3-RPC init wave" },
                  }),
                );
              }
            }, 1500);
          }
          return;
        }
        if (msg.method === "thread/loaded/list") {
          ws.send(JSON.stringify({ id: msg.id, result: { data: [thread] } }));
          return;
        }
        if (msg.method === "thread/resume") {
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: { thread: { id: thread, status: { type: "idle" } } },
            }),
          );
          return;
        }
        if (msg.method === "turn/start") {
          serverTurnStarts++;
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: { turn: { id: "turn-1", status: "inProgress" } },
            }),
          );
          return;
        }
        ws.send(JSON.stringify({ id: msg.id, result: {} }));
      },
    },
  });
  chmodSync(socketPath, 0o600);

  const ownerProc = Bun.spawn(
    [process.execPath, "-e", "setInterval(() => {}, 1000)", "app-server", `unix://${socketPath}`],
    { stdout: "ignore", stderr: "ignore" },
  );

  try {
    const pane = `codex:${thread}`;
    const ticks = startTicks(ownerProc.pid);
    expect(ticks).toBeTruthy();
    const record: SessionRecord = {
      id: "e".repeat(32),
      provider: "codex",
      title: "Direct WS ACP Backend",
      cwd: dir,
      archived: false,
      pane_id: pane,
      terminal_id: pane,
      workspace_id: "direct",
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
    };
    await catalogWrite({ revision: 0, sessions: [record] });
    writeFileSync(
      registryPath(pane),
      JSON.stringify({
        protocol: 1,
        pane,
        pid: ownerProc.pid,
        start_ticks: ticks,
        socket: socketPath,
        last_open_ms: Date.now(),
      }),
    );

    const events: RpcMessage[] = [];
    const backend = await connectBackend(
      record,
      "none",
      (message) => events.push(message),
      () => {},
    );
    expect(backend.thread).toBe(thread);
    expect(backend.model).toBe("gpt-5.4");
    expect(backend.status).toBe("idle");
    expect(sawConcurrentWave).toBe(true);
    const backendWs = activeWs;

    // Outbound turn/start via ACP connectBackend must persist approvalPolicy
    // without unlocking a standalone strict delegation (only human UI proxy turns unlock).
    await patchSession(record.id, { delegation: { policy: "strict" } });
    await backend.call("turn/start", { threadId: thread, approvalPolicy: "on-request" });
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");
    expect((await catalogRead()).sessions.find((s) => s.id === record.id)?.delegation?.policy).toBe(
      "strict",
    );

    // Human UI proxy turn (observeCodexHumanTurn via websocketProxy) unlocks standalone strict -> human_in_the_loop.
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: thread, approvalPolicy: "never" },
      }),
    );
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("never");
    expect((await catalogRead()).sessions.find((s) => s.id === record.id)?.delegation?.policy).toBe(
      "human_in_the_loop",
    );

    // Omitted/default approvalPolicy on standalone auto must NOT downgrade auto.
    await patchSession(record.id, {
      delegation: {
        policy: "auto",
        inheritedFromParent: true,
        spawnedBy: { machine: "mini", sessionId: "f".repeat(32) },
      },
    });
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({ method: "turn/start", params: { threadId: thread } }),
    );
    const keptAuto = (await catalogRead()).sessions.find((s) => s.id === record.id)?.delegation;
    expect(keptAuto?.policy).toBe("auto");
    expect(keptAuto?.inheritedFromParent).toBe(true);
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("never");

    // B-1 regression: >256 KiB (320 KiB) turn/start sent through real websocketProxy MUST be
    // observed before forwarding, record approvalPolicy="on-request", and downgrade standalone auto.
    const largePrompt = "x".repeat(320 * 1024);
    const largeLine = JSON.stringify({
      id: 901,
      method: "turn/start",
      params: {
        threadId: thread,
        approvalPolicy: "on-request",
        input: [{ type: "text", text: largePrompt }],
      },
    });
    expect(Buffer.byteLength(largeLine)).toBeGreaterThan(256 * 1024);
    const turnsBeforeLarge = serverTurnStarts;
    const proxyOut: Buffer[] = [];
    let closeLargeInput: (() => void) | undefined;
    await websocketProxy(
      socketPath,
      new ReadableStream({
        start(controller) {
          closeLargeInput = () => controller.close();
          controller.enqueue(Buffer.from(`${largeLine}\n`));
        },
      }),
      (data) => {
        proxyOut.push(data);
        closeLargeInput?.();
      },
      (line) => observeCodexHumanTurn(pane, line.toString("utf8")),
    );
    expect(serverTurnStarts).toBe(turnsBeforeLarge + 1);
    expect(Buffer.concat(proxyOut).toString("utf8")).toContain('"id":901');
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");
    const downgraded = (await catalogRead()).sessions.find((s) => s.id === record.id)?.delegation;
    expect(downgraded?.policy).toBe("human_in_the_loop");
    expect(downgraded?.inheritedFromParent).toBeUndefined();
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({ method: "turn/start", params: { threadId: thread } }),
    );
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");

    // B-2 regression: catalog lock contention in websocketProxy beforeSend MUST fail closed,
    // NEVER forward turn/start to the backend, AND NEVER overwrite prior "on-request" with "never".
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");
    const blockedNeverLine = JSON.stringify({
      id: 902,
      method: "turn/start",
      params: { threadId: thread, approvalPolicy: "never" },
    });
    const releaseLock = tryLock(join(catalogRoot(), "sessions.lock"));
    expect(releaseLock).toBeDefined();
    let blockedOutputs = 0;
    const turnsBeforeBlocked = serverTurnStarts;
    try {
      await expect(
        websocketProxy(
          socketPath,
          new ReadableStream({
            start(controller) {
              controller.enqueue(Buffer.from(`${blockedNeverLine}\n`));
              controller.close();
            },
          }),
          () => {
            blockedOutputs++;
          },
          (line) => observeCodexHumanTurn(pane, line.toString("utf8"), { lockTimeoutMs: 60 }),
        ),
      ).rejects.toThrow("lock timed out");
      expect(blockedOutputs).toBe(0);
      expect(serverTurnStarts).toBe(turnsBeforeBlocked);
      expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");
    } finally {
      releaseLock?.();
    }

    // Round 3 B-2 reverse-failure regression: on a standalone `strict` Codex session (even with
    // host config.toml `approval_policy = "never"`), if persisting the per-turn permission file
    // fails (e.g. regular file blocking `permissions` dir), websocketProxy MUST fail closed,
    // forward 0 turn/start frames, AND keep `sessions.json` at `strict` without unlocking it.
    writeFileSync(join(codexHome, "config.toml"), 'approval_policy = "never"\n', { mode: 0o600 });
    await patchSession(record.id, { delegation: { policy: "strict" } });
    const revBeforePermFail = (await catalogRead()).revision;
    const permDirPath = join(dir, ".local/state/kite/codex/permissions");
    rmSync(permDirPath, { recursive: true, force: true });
    writeFileSync(permDirPath, "not-a-directory");
    const turnsBeforePermFail = serverTurnStarts;
    try {
      await expect(
        websocketProxy(
          socketPath,
          new ReadableStream({
            start(controller) {
              controller.enqueue(
                Buffer.from(
                  `${JSON.stringify({
                    id: 903,
                    method: "turn/start",
                    params: { threadId: thread, approvalPolicy: "on-request" },
                  })}\n`,
                ),
              );
              controller.close();
            },
          }),
          () => {},
          (line) => observeCodexHumanTurn(pane, line.toString("utf8")),
        ),
      ).rejects.toThrow();
      expect(serverTurnStarts).toBe(turnsBeforePermFail);
      const afterPermFail = await catalogRead();
      expect(afterPermFail.revision).toBe(revBeforePermFail);
      expect(afterPermFail.sessions.find((s) => s.id === record.id)?.delegation?.policy).toBe(
        "strict",
      );
    } finally {
      rmSync(permDirPath, { force: true });
    }

    // Also test commit-phase rollback: `permissions/<thread>.json` occupied by a directory causes
    // rename/commit to fail AFTER catalog staging; sessions.json MUST roll back to `strict`.
    mkdirSync(join(permDirPath, `${thread}.json`), { recursive: true, mode: 0o700 });
    const revBeforeRollback = (await catalogRead()).revision;
    try {
      await expect(
        observeCodexHumanTurn(
          pane,
          JSON.stringify({
            method: "turn/start",
            params: { threadId: thread, approvalPolicy: "on-request" },
          }),
        ),
      ).rejects.toThrow();
      const afterRollback = await catalogRead();
      expect(afterRollback.revision).toBe(revBeforeRollback);
      expect(afterRollback.sessions.find((s) => s.id === record.id)?.delegation?.policy).toBe(
        "strict",
      );
    } finally {
      rmSync(join(permDirPath, `${thread}.json`), { recursive: true, force: true });
    }

    // Round 4 B-2 post-rename dir-fsync failure regression:
    // (1) On a `human_in_the_loop` session with existing `on-request`, if `never` replaces the
    //     permission file and parent dir fsync fails, websocketProxy MUST NOT forward the turn
    //     and MUST roll back the permission file to `on-request`.
    await patchSession(record.id, { delegation: { policy: "human_in_the_loop" } });
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: thread, approvalPolicy: "on-request" },
      }),
    );
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");
    const permFilePath = join(permDirPath, `${thread}.json`);
    const readRawPermPolicy = () =>
      existsSync(permFilePath)
        ? (JSON.parse(readFileSync(permFilePath, "utf8")) as { approval_policy?: string })
            .approval_policy
        : undefined;
    const observedDuringSync: Array<string | undefined> = [];
    const failPermDirSync = (targetDir: string) => {
      if (targetDir === permDirPath) {
        observedDuringSync.push(readRawPermPolicy());
        throw new Error("simulated permissions dir fsync failure");
      }
      syncDirectory(targetDir);
    };
    const turnsBeforeSyncFail = serverTurnStarts;
    let syncFailOutputs = 0;
    await expect(
      websocketProxy(
        socketPath,
        new ReadableStream({
          start(controller) {
            controller.enqueue(
              Buffer.from(
                `${JSON.stringify({
                  id: 904,
                  method: "turn/start",
                  params: { threadId: thread, approvalPolicy: "never" },
                })}\n`,
              ),
            );
            controller.close();
          },
        }),
        () => {
          syncFailOutputs++;
        },
        (line) =>
          observeCodexHumanTurn(pane, line.toString("utf8"), {
            syncDir: failPermDirSync,
          }),
      ),
    ).rejects.toThrow("simulated permissions dir fsync failure");
    expect(observedDuringSync).toEqual(["never"]);
    expect(syncFailOutputs).toBe(0);
    expect(serverTurnStarts).toBe(turnsBeforeSyncFail);
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");

    // (2) Existing `on-request` + `"default"` (Remove) where unlink succeeds then parent dir fsync
    //     fails MUST restore `on-request` and not forward.
    observedDuringSync.length = 0;
    await expect(
      observeCodexHumanTurn(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: thread, approvalPolicy: "default" },
        }),
        { syncDir: failPermDirSync },
      ),
    ).rejects.toThrow("simulated permissions dir fsync failure");
    expect(observedDuringSync).toEqual([undefined]);
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");

    // (3) Absent permission file + `strict` catalog + `never` turn where both renames succeed then
    //     permissions dir fsync fails MUST remove the newly written `never` file AND roll back
    //     `sessions.json` to `strict` with unchanged revision.
    rmSync(permFilePath, { force: true });
    await patchSession(record.id, { delegation: { policy: "strict" } });
    const revBeforeStrictSyncFail = (await catalogRead()).revision;
    observedDuringSync.length = 0;
    await expect(
      observeCodexHumanTurn(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: thread, approvalPolicy: "never" },
        }),
        { syncDir: failPermDirSync },
      ),
    ).rejects.toThrow("simulated permissions dir fsync failure");
    expect(observedDuringSync).toEqual(["never"]);
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBeUndefined();
    const afterStrictSyncFail = await catalogRead();
    expect(afterStrictSyncFail.revision).toBe(revBeforeStrictSyncFail);
    expect(afterStrictSyncFail.sessions.find((s) => s.id === record.id)?.delegation?.policy).toBe(
      "strict",
    );

    // Round 5 B-2 concurrency & CAS rollback regressions:
    // (1) Shared `permissions.lock`: ACP `observeCodexProxyLine`, UI `observeCodexHumanTurn`
    //     (including when `sessions.json` is absent), and `readCodexTurnApprovalPolicy` all
    //     serialize on `permissions.lock` and fail closed on lock contention.
    await patchSession(record.id, { delegation: { policy: "human_in_the_loop" } });
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: thread, approvalPolicy: "on-request" },
      }),
    );
    const heldPermLock = tryLock(codexPermissionsLock());
    expect(heldPermLock).toBeDefined();
    try {
      expect(() =>
        observeCodexProxyLine(
          pane,
          JSON.stringify({
            method: "turn/start",
            params: { threadId: thread, approvalPolicy: "never" },
          }),
          { lockTimeoutMs: 60 },
        ),
      ).toThrow("lock timed out");
      expect(() => readCodexTurnApprovalPolicy(pane, thread, { lockTimeoutMs: 60 })).toThrow(
        "lock timed out",
      );
      await expect(
        observeCodexHumanTurn(
          pane,
          JSON.stringify({
            method: "turn/start",
            params: { threadId: thread, approvalPolicy: "never" },
          }),
          { lockTimeoutMs: 60 },
        ),
      ).rejects.toThrow("lock timed out");
      // Even when `sessions.json` does not exist, UI proxy STILL acquires `permissions.lock`.
      const catalogBackup = readFileSync(join(catalogRoot(), "sessions.json"));
      rmSync(join(catalogRoot(), "sessions.json"));
      try {
        await expect(
          observeCodexHumanTurn(
            pane,
            JSON.stringify({
              method: "turn/start",
              params: { threadId: thread, approvalPolicy: "never" },
            }),
            { lockTimeoutMs: 60 },
          ),
        ).rejects.toThrow("lock timed out");
      } finally {
        writeFileSync(join(catalogRoot(), "sessions.json"), catalogBackup, { mode: 0o600 });
      }
    } finally {
      heldPermLock?.();
    }
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");

    // (2) Round 5 exact interleaving (Write rollback CAS vs concurrent delete):
    //     existing `never` -> UI writes `on-request`, concurrent update deletes perm file before
    //     `syncDir` fails -> rollback MUST NOT resurrect stale `never`!
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: thread, approvalPolicy: "never" },
      }),
    );
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("never");
    const turnsBeforeCasDel = serverTurnStarts;
    await expect(
      websocketProxy(
        socketPath,
        new ReadableStream({
          start(controller) {
            controller.enqueue(
              Buffer.from(
                `${JSON.stringify({
                  id: 905,
                  method: "turn/start",
                  params: { threadId: thread, approvalPolicy: "on-request" },
                })}\n`,
              ),
            );
            controller.close();
          },
        }),
        () => {},
        (line) =>
          observeCodexHumanTurn(pane, line.toString("utf8"), {
            syncDir: (targetDir) => {
              if (targetDir === permDirPath) {
                expect(readRawPermPolicy()).toBe("on-request");
                rmSync(permFilePath, { force: true });
                throw new Error("simulated concurrent delete before sync error");
              }
              syncDirectory(targetDir);
            },
          }),
      ),
    ).rejects.toThrow("simulated concurrent delete before sync error");
    expect(serverTurnStarts).toBe(turnsBeforeCasDel);
    expect(existsSync(permFilePath)).toBe(false);
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBeUndefined();

    // (3) Write rollback CAS vs concurrent replacement: existing `never` -> UI writes `on-request`,
    //     concurrent update atomically replaces file with `untrusted` before `syncDir` fails ->
    //     rollback MUST preserve `untrusted` (not overwrite with stale `never`).
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: thread, approvalPolicy: "never" },
      }),
    );
    await expect(
      observeCodexHumanTurn(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: thread, approvalPolicy: "on-request" },
        }),
        {
          syncDir: (targetDir) => {
            if (targetDir === permDirPath) {
              expect(readRawPermPolicy()).toBe("on-request");
              rmSync(permFilePath, { force: true });
              writeFileSync(
                permFilePath,
                JSON.stringify({
                  protocol: 1,
                  pane,
                  pid: ownerProc.pid,
                  start_ticks: ticks,
                  thread_id: thread,
                  approval_policy: "untrusted",
                  updated_ms: Date.now() + 1,
                }),
                { mode: 0o600 },
              );
              throw new Error("simulated concurrent replace before sync error");
            }
            syncDirectory(targetDir);
          },
        },
      ),
    ).rejects.toThrow("simulated concurrent replace before sync error");
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("untrusted");

    // (4) Remove rollback CAS (`atomicBytesIfAbsent`) vs concurrent creation: existing `never` ->
    //     UI sends `"default"` (unlinks), concurrent update creates `on-request` before `syncDir`
    //     fails -> rollback hits EEXIST and MUST preserve `on-request` (not resurrect `never`).
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: thread, approvalPolicy: "never" },
      }),
    );
    await expect(
      observeCodexHumanTurn(
        pane,
        JSON.stringify({
          method: "turn/start",
          params: { threadId: thread, approvalPolicy: "default" },
        }),
        {
          syncDir: (targetDir) => {
            if (targetDir === permDirPath) {
              expect(existsSync(permFilePath)).toBe(false);
              writeFileSync(
                permFilePath,
                JSON.stringify({
                  protocol: 1,
                  pane,
                  pid: ownerProc.pid,
                  start_ticks: ticks,
                  thread_id: thread,
                  approval_policy: "on-request",
                  updated_ms: Date.now() + 1,
                }),
                { mode: 0o600 },
              );
              throw new Error("simulated concurrent create after unlink before sync error");
            }
            syncDirectory(targetDir);
          },
        },
      ),
    ).rejects.toThrow("simulated concurrent create after unlink before sync error");
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");

    // Round 6 B-3 regression: after human UI downgrades standalone `auto` -> `human_in_the_loop`
    // + `on-request`, a stale ACP `backend.call("turn/start", { approvalPolicy: "never" })` MUST
    // re-check `sessions.json` under `sessions.lock -> permissions.lock`, reject before touching
    // `permissions/<thread>.json`, and forward 0 frames to the Codex backend.
    await patchSession(record.id, {
      delegation: {
        policy: "auto",
        inheritedFromParent: true,
        spawnedBy: { machine: "mini", sessionId: "f".repeat(32) },
      },
    });
    await observeCodexHumanTurn(
      pane,
      JSON.stringify({
        method: "turn/start",
        params: { threadId: thread, approvalPolicy: "on-request" },
      }),
    );
    expect((await catalogRead()).sessions.find((s) => s.id === record.id)?.delegation?.policy).toBe(
      "human_in_the_loop",
    );
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");
    const turnsBeforeStaleAuto = serverTurnStarts;
    await expect(
      backend.call("turn/start", { threadId: thread, approvalPolicy: "never" }),
    ).rejects.toThrow('session cannot escalate to "auto" policy from a non-automatic delegation');
    expect(serverTurnStarts).toBe(turnsBeforeStaleAuto);
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");
    expect((await catalogRead()).sessions.find((s) => s.id === record.id)?.delegation?.policy).toBe(
      "human_in_the_loop",
    );
    // Also verify ACP `never` waits on `sessions.lock` (same lock order as UI proxies).
    const holdCatalogForAcp = tryLock(join(catalogRoot(), "sessions.lock"));
    expect(holdCatalogForAcp).toBeDefined();
    try {
      expect(() =>
        observeCodexProxyLine(
          pane,
          JSON.stringify({
            method: "turn/start",
            params: { threadId: thread, approvalPolicy: "never" },
          }),
          { lockTimeoutMs: 60 },
        ),
      ).toThrow("lock timed out");
    } finally {
      holdCatalogForAcp?.();
    }
    expect(readCodexTurnApprovalPolicy(pane, thread)).toBe("on-request");

    // Upstream close must emit _kite/backend_closed.
    backendWs?.close();
    for (let i = 0; i < 40 && !events.some((e) => e.method === "_kite/backend_closed"); i++) {
      await Bun.sleep(15);
    }
    expect(events).toContainEqual({
      method: "_kite/backend_closed",
      params: { threadId: thread },
    });
    expect(existsSync(socketPath)).toBe(true);
    backend.close();
  } finally {
    if (waveTimer) clearTimeout(waveTimer);
    server.stop(true);
    ownerProc.kill("SIGTERM");
    await ownerProc.exited;
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});

test("connectBackend never returns a dead Codex WebSocket without emitting _kite/backend_closed", async () => {
  const saved = {
    HOME: process.env.HOME,
    CODEX_HOME: process.env.CODEX_HOME,
    PATH: process.env.PATH,
    KITE_AGENT_RESOURCE_CONTROL: process.env.KITE_AGENT_RESOURCE_CONTROL,
  };
  const dir = mkdtempSync(join(root, "acp-early-close-"));
  const binDir = join(dir, "bin");
  const codexHome = join(dir, ".codex");
  const thread = "66666666-7777-4888-8999-aaaaaaaaaaaa";
  const rollout = join(codexHome, "sessions", "2026", "12", "19", `rollout-2026-${thread}.jsonl`);
  mkdirSync(binDir, { recursive: true });
  mkdirSync(join(codexHome, "sessions", "2026", "12", "19"), { recursive: true });
  writeFileSync(rollout, "{}\n");
  writeFileSync(join(binDir, "codex"), "#!/bin/sh\nexit 0\n", { mode: 0o700 });
  process.env.HOME = dir;
  process.env.CODEX_HOME = codexHome;
  process.env.PATH = `${binDir}:${saved.PATH ?? ""}`;
  process.env.KITE_AGENT_RESOURCE_CONTROL = "0";

  const socketPath = join(dir, "early-close.sock");
  const server = Bun.serve({
    unix: socketPath,
    fetch(req, srv) {
      if (srv.upgrade(req)) return;
      return new Response("upgrade required", { status: 426 });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw)) as { id?: number; method?: string };
        if (!msg.id) return;
        if (msg.method === "initialize") {
          ws.send(JSON.stringify({ id: msg.id, result: { userAgent: "fake-codex" } }));
        } else if (msg.method === "model/list") {
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: {
                data: [
                  {
                    model: "gpt-5.4",
                    displayName: "GPT-5.4",
                    isDefault: true,
                    defaultReasoningEffort: "high",
                    supportedReasoningEfforts: [{ reasoningEffort: "high" }],
                  },
                ],
                nextCursor: null,
              },
            }),
          );
        } else if (msg.method === "config/read") {
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: { config: { model: "gpt-5.4", model_reasoning_effort: "high" } },
            }),
          );
        } else if (msg.method === "thread/loaded/list") {
          ws.send(JSON.stringify({ id: msg.id, result: { data: [thread] } }));
        } else if (msg.method === "thread/read") {
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: { thread: { id: thread, path: rollout, status: { type: "idle" } } },
            }),
          );
        } else if (msg.method === "thread/resume") {
          // Close the WebSocket immediately after replying to thread/resume.
          ws.send(
            JSON.stringify({
              id: msg.id,
              result: { thread: { id: thread, status: { type: "idle" } } },
            }),
          );
          ws.close();
        }
      },
    },
  });
  chmodSync(socketPath, 0o600);
  const ownerProc = Bun.spawn(
    [process.execPath, "-e", "setInterval(() => {}, 1000)", "app-server", `unix://${socketPath}`],
    { stdout: "ignore", stderr: "ignore" },
  );

  try {
    const pane = `codex:${thread}`;
    const ticks = startTicks(ownerProc.pid) ?? "";
    expect(ticks).toBeTruthy();
    const record: SessionRecord = {
      id: "d".repeat(32),
      provider: "codex",
      title: "Early Close Direct WS",
      cwd: dir,
      archived: false,
      pane_id: pane,
      terminal_id: pane,
      workspace_id: "direct",
      reference: { source: "kite:codex", agent: "codex", kind: "id", value: thread },
    };
    await catalogWrite({ revision: 0, sessions: [record] });
    writeFileSync(
      registryPath(pane),
      JSON.stringify({
        protocol: 1,
        pane,
        pid: ownerProc.pid,
        start_ticks: ticks,
        socket: socketPath,
        last_open_ms: Date.now(),
      }),
    );

    const events: RpcMessage[] = [];
    let rejected = false;
    let returned: Awaited<ReturnType<typeof connectBackend>> | undefined;
    try {
      returned = await connectBackend(
        record,
        "none",
        (message) => events.push(message),
        () => {},
      );
    } catch (error) {
      rejected = true;
      expect(String(error)).toContain("native runtime disconnected");
    }
    if (!rejected) {
      // If connectBackend resolved before the close packet arrived, _kite/backend_closed MUST arrive.
      for (let i = 0; i < 40 && !events.some((e) => e.method === "_kite/backend_closed"); i++) {
        await Bun.sleep(15);
      }
      expect(events).toContainEqual({
        method: "_kite/backend_closed",
        params: { threadId: thread },
      });
      returned?.close();
    }
  } finally {
    server.stop(true);
    ownerProc.kill("SIGTERM");
    await ownerProc.exited;
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
});
